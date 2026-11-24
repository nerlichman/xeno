# frozen_string_literal: true

require "test_helper"
require "open3"

# A park is one commit: the turn and session waits, session.waiting, and the debt for the
# channel's input request land together or not at all. The card is delivered after the commit,
# and a process killed before it posts leaves a debt the reaper pays. Real SIGKILLs, in a
# separate process, at each point.
class ParkCrashTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  self.use_transactional_tests = false

  DUMMY_ROOT = File.expand_path("dummy", __dir__)
  SCRIPT = File.expand_path("integration_scripts/park_crash.rb", __dir__)

  setup do
    Xeno.definition
    @fake_slack = FakeSlack.new.start
    @channel = Xeno.channel(:slack) do
      signing_secret "test-signing-secret"
      bot_token "xoxb-test-token"
    end
    @channel.api_base(@fake_slack.url)
    @sessions = []
    @fake = start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("Charged.")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_park_crash_#{SecureRandom.hex(4)}")
      end
    end
  end

  teardown do
    @fake_slack.stop
    Xeno::Channels.registry.delete(:slack)
    @sessions.each do |session|
      fresh = Xeno::Session.find_by(id: session.id) || next
      chat = fresh.chat
      fresh.destroy
      chat.destroy
    end
  end

  def crash_park(at)
    out, status = Open3.capture2e(
      { "RAILS_ENV" => "test", "LC_ALL" => "en_US.UTF-8", "RUBYOPT" => "-Eutf-8",
        "FAKE_LLM_URL" => @fake.url, "FAKE_SLACK_URL" => @fake_slack.url,
        "CRASH_AT" => at, "THREAD_TS" => "#{Time.now.to_i}.#{SecureRandom.hex(3)}" },
      "bin/rails", "runner", SCRIPT, chdir: DUMMY_ROOT
    )
    assert_equal 9, status.termsig, "the park must die by signal 9 (output: #{out})"
    refute_includes out, "UNREACHABLE"
    session = Xeno::Session.find(out[/SESSION_ID=(\d+)/, 1])
    @sessions << session
    session
  end

  def event_types(session)
    session.events.order(:index).pluck(:event_type)
  end

  test "a kill as session.waiting is written leaves neither wait; the reclaimed turn parks with both" do
    session = crash_park("waiting_event")
    turn = session.turns.sole

    assert_equal "running", turn.reload.status, "the turn's wait rolled back with the event"
    assert_equal "running", session.reload.status, "the session's wait rolled back with the event"
    assert_not_includes event_types(session), "session.waiting"
    assert_equal "pending_approval", turn.actions.sole.status, "the recorded request survives"
    assert_empty @fake_slack.posts

    # The worker is gone: its heartbeat goes stale, the reaper hands the turn to a fresh run.
    turn.update_columns(heartbeat_at: 1.hour.ago)
    assert_enqueued_with(job: Xeno::TurnJob, args: [ turn.id ]) { Xeno::Reaper.sweep! }
    assert_equal :parked, Xeno::TurnRunner.new(Xeno::Turn.find(turn.id)).run

    assert_equal %w[waiting waiting], [ turn.reload.status, session.reload.status ]
    assert_equal 1, event_types(session).count("session.waiting")
    assert_equal 1, event_types(session).count("input.requested"), "the request is not asked twice"
    assert_match(/Approval needed/, @fake_slack.posts.sole["text"])
  end

  test "a kill before the card is posted leaves a debt the reaper pays, once" do
    session = crash_park("delivery")
    turn = session.turns.sole

    assert_equal %w[waiting waiting], [ turn.reload.status, session.reload.status ]
    assert_equal %w[input.requested session.waiting], event_types(session).last(2)
    assert_empty @fake_slack.posts, "the card never left the dead process"

    Xeno::Reaper.sweep! # a fresh park: its own delivery may still be in flight
    assert_empty @fake_slack.posts

    Xeno::Reaper.sweep!(stale_before: 1.second.from_now)
    card = @fake_slack.posts.sole
    assert_equal "CPARK", card["channel"]
    assert_equal "xeno_input_#{turn.actions.sole.id}", card["blocks"].last["block_id"]

    Xeno::Reaper.sweep!(stale_before: 1.second.from_now)
    assert_equal 1, @fake_slack.posts.size, "the debt is paid once"
  end
end
