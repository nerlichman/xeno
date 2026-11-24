# frozen_string_literal: true

require "test_helper"
require "open3"

# The durability proof for tool calls: a real `kill -9` in each window around a tool body, then a
# genuinely fresh process that claims the stale turn and finishes it. A call that started never
# runs again: the resume reads it as interrupted, and the model is told its outcome is unknown.
# Calls recorded before the kill replay without running. The fake LLM lives in THIS process and
# serves every short-lived worker.
class KillResumeTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  DUMMY_ROOT = File.expand_path("dummy", __dir__)
  SCRIPT = File.expand_path("integration_scripts/kill_resume.rb", __dir__)

  setup do
    @turn_ids = []
  end

  teardown do
    @turn_ids.each do |turn_id|
      session = Xeno::Turn.find_by(id: turn_id)&.session
      chat = session&.chat
      session&.destroy
      chat&.destroy
    end
  end

  def run_script(env)
    Open3.capture2e(
      {
        "RAILS_ENV" => "test",
        "LC_ALL" => "en_US.UTF-8",
        "RUBYOPT" => "-Eutf-8"
      }.merge(env),
      "bin/rails", "runner", SCRIPT,
      chdir: DUMMY_ROOT
    )
  end

  # Runs the park phase and returns the turn id, asserting the process died by SIGKILL unless the
  # window parks first.
  def park_phase(env, killed: true)
    out, status = run_script(env.merge("MODE" => "park"))
    turn_id = out[/TURN_ID=(\d+)/, 1]
    assert turn_id, "park phase must print the turn id (output: #{out})"
    @turn_ids << turn_id.to_i

    if killed
      assert_equal 9, status.termsig, "expected death by signal 9, got: #{status.inspect} (output: #{out})"
      refute_match(/RESULT=/, out)
    else
      assert status.success?, "park phase failed: #{out}"
      assert_includes out, "RESULT=parked"
    end
    turn_id
  end

  def two_call_fake
    start_fake_llm do |body|
      if FakeLLM.tool_result_count(body) >= 2
        FakeLLM.text("survived the crash")
      else
        FakeLLM.tool_call(
          [ [ "record_alpha", { note: "alpha" }, "call_kr_record" ],
            [ "kill_bomb", {}, "call_kr_bomb" ] ]
        )
      end
    end
  end

  def runs(counter_file)
    File.readlines(counter_file).map(&:strip)
  end

  def assert_bomb_interrupted(turn)
    assert_equal "completed", turn.status
    statuses = turn.actions.order(:id).pluck(:tool_name, :status)
    assert_equal [ [ "record_alpha", "completed" ], [ "kill_bomb", "interrupted" ] ], statuses

    messages = turn.session.chat.messages_association.order(:id)
    assert_equal %w[system user assistant tool tool assistant], messages.pluck(:role)
    bomb_result = messages.where(role: "tool").last
    assert_equal Xeno::Action::INTERRUPTED_RESULT, bomb_result.content,
      "the model reads that the call did not finish and its outcome is unknown"

    results = turn.session.events.where(event_type: "call.settled").order(:index).map(&:data)
    assert_equal [ [ "record_alpha", "completed" ], [ "kill_bomb", "interrupted" ] ],
      results.map { |data| data.values_at("tool", "outcome") }, "one settled event per call, matching the ledger"
    started = turn.session.events.where(event_type: "call.started").order(:index).map { |e| e.data["tool"] }
    assert_equal %w[record_alpha kill_bomb], started, "the killed call's start mark reached the stream before its body"
  end

  test "kill -9 inside a tool body: the fresh process never runs the started call again" do
    fake = two_call_fake

    Dir.mktmpdir do |dir|
      counter_file = File.join(dir, "counter.txt")
      base_env = { "FAKE_LLM_URL" => fake.url, "COUNTER_FILE" => counter_file }

      turn_id = park_phase(base_env)
      turn = Xeno::Turn.find(turn_id.to_i)
      assert_equal "running", turn.status, "the dead worker left the turn mid-claim"
      assert_equal [ "executed alpha", "bomb ran" ], runs(counter_file)
      assert_equal %w[completed running], turn.actions.order(:id).pluck(:status),
        "the start mark committed before the body"

      out2, status2 = run_script(base_env.merge("MODE" => "resume", "TURN_ID" => turn_id, "DISARM" => "1"))
      assert status2.success?, "resume phase failed: #{out2}"
      assert_includes out2, "RESULT=completed STATUS=completed"
      assert_includes out2, "FINAL=survived the crash"

      assert_equal [ "executed alpha", "bomb ran" ], runs(counter_file),
        "a recorded call replayed and the started call never ran again"
      assert_bomb_interrupted(turn.reload)
    end
  end

  test "kill -9 after a tool body returned, before its result committed: the call does not run again" do
    fake = two_call_fake

    Dir.mktmpdir do |dir|
      counter_file = File.join(dir, "counter.txt")
      base_env = { "FAKE_LLM_URL" => fake.url, "COUNTER_FILE" => counter_file }

      turn_id = park_phase(base_env.merge("WINDOW" => "returned"))
      turn = Xeno::Turn.find(turn_id.to_i)
      assert_equal [ "executed alpha", "bomb ran" ], runs(counter_file)
      assert_equal %w[completed running], turn.actions.order(:id).pluck(:status), "the result never committed"

      out2, status2 = run_script(base_env.merge("MODE" => "resume", "TURN_ID" => turn_id, "DISARM" => "1"))
      assert status2.success?, "resume phase failed: #{out2}"
      assert_includes out2, "RESULT=completed STATUS=completed"

      assert_equal [ "executed alpha", "bomb ran" ], runs(counter_file), "the body ran once; its result is lost"
      assert_bomb_interrupted(turn.reload)
    end
  end

  test "kill -9 inside an approved call's body: the resume neither runs it again nor asks again" do
    fake = start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("checked before trying again")
      else
        FakeLLM.tool_call("gated_bomb", {}, id: "call_kr_gated")
      end
    end

    Dir.mktmpdir do |dir|
      counter_file = File.join(dir, "counter.txt")
      base_env = { "FAKE_LLM_URL" => fake.url, "COUNTER_FILE" => counter_file, "WINDOW" => "approved" }

      turn_id = park_phase(base_env, killed: false)
      turn = Xeno::Turn.find(turn_id.to_i)
      action = turn.actions.sole
      Xeno::Inputs.approve!(action, principal: { "user" => "approver" })

      out2, status2 = run_script(base_env.merge("MODE" => "resume", "TURN_ID" => turn_id))
      assert_equal 9, status2.termsig, "the approved call's body kills the resuming process (output: #{out2})"
      assert_equal [ "bomb ran" ], runs(counter_file)
      assert_equal "running", action.reload.status

      out3, status3 = run_script(base_env.merge("MODE" => "resume", "TURN_ID" => turn_id, "DISARM" => "1"))
      assert status3.success?, "second resume failed: #{out3}"
      assert_includes out3, "RESULT=completed STATUS=completed"
      assert_includes out3, "FINAL=checked before trying again"

      assert_equal [ "bomb ran" ], runs(counter_file), "an approved call that started never runs again"
      action.reload
      assert_equal "interrupted", action.status
      assert_equal({ "user" => "approver" }, action.resolved_by, "the approval stays on record")
      assert_equal Xeno::Action::INTERRUPTED_RESULT,
        turn.session.chat.messages_association.where(role: "tool").sole.content
      assert_equal 1, turn.session.events.where(event_type: "interaction.opened").count, "nobody is asked again"
    end
  end
end
