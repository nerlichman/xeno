# frozen_string_literal: true

require "test_helper"

# Regression: a cancel requested while a turn ran was missed whenever the turn's steps were quick.
# RubyLLM reads the persisted flag only at its own checkpoints and at most once a second, so the
# turn ran to the end with the flag still set. The runner now reads the flag before each model
# call and each tool call: whatever is in flight finishes, nothing after it starts, and the turn
# ends cancelled.
class CancelRunningTest < ActiveSupport::TestCase
  class Lookup < Xeno::Tool
    description "Looks something up."

    class << self
      attr_accessor :runs, :cancel_on_run
    end

    def execute
      Lookup.runs += 1
      CancelRunningTest.request_cancel(session) if Lookup.cancel_on_run
      { found: true }
    end
  end

  # What the cancel endpoint does, on a record of its own, as another process would.
  def self.request_cancel(session)
    Xeno::Session.find(session.id).chat.cancel
  end

  setup do
    Lookup.runs = 0
    Lookup.cancel_on_run = false
    @definition = TestDefinition.new(tools: { "lookup" => Lookup })
  end

  def open_session
    Xeno::Session.open!(message: "look it up", definition: @definition)
  end

  def run_turn(session)
    Xeno::TurnRunner.new(session.turns.sole, definition: @definition).run
  end

  def settled(session)
    session.events.where(event_type: %w[model.settled call.settled turn.settled]).order(:index)
           .map { |event| [ event.event_type, event.data["outcome"] ] }
  end

  test "a cancel during a model call lands before the tool it asked for" do
    session = nil
    fake = start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("found it")
      else
        CancelRunningTest.request_cancel(session)
        FakeLLM.tool_call("lookup", {}, id: "call_cancel_model")
      end
    end
    session = open_session

    assert_equal :cancelled, run_turn(session)
    assert_equal 0, Lookup.runs
    assert_equal 1, fake.requests.size, "no model call after the cancel"
    assert_equal "denied", session.turns.sole.actions.sole.status
    assert_equal [ [ "model.settled", "completed" ], [ "call.settled", "denied" ], [ "turn.settled", "cancelled" ] ],
                 settled(session)
  end

  test "a cancel during a tool call lets the tool finish and starts no model call after it" do
    fake = start_fake_llm do |body|
      FakeLLM.tool_result?(body) ? FakeLLM.text("found it") : FakeLLM.tool_call("lookup", {}, id: "call_cancel_tool")
    end
    Lookup.cancel_on_run = true
    session = open_session

    assert_equal :cancelled, run_turn(session)
    assert_equal 1, Lookup.runs
    assert_equal 1, fake.requests.size, "no model call after the cancel"
    assert_equal [ [ "model.settled", "completed" ], [ "call.settled", "completed" ], [ "turn.settled", "cancelled" ] ],
                 settled(session)
  end

  test "a cancel during the first call of a batch never starts the next one" do
    fake = start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("found both")
      else
        FakeLLM.tool_call([ [ "lookup", {}, "call_cancel_first" ], [ "lookup", {}, "call_cancel_second" ] ])
      end
    end
    Lookup.cancel_on_run = true
    session = open_session

    assert_equal :cancelled, run_turn(session)
    assert_equal 1, Lookup.runs
    assert_equal 1, fake.requests.size
    assert_equal %w[completed denied], session.turns.sole.actions.order(:id).pluck(:status)
    messages = session.chat.to_llm.messages
    assert_equal messages.find(&:tool_call?).tool_calls.keys, messages.select { |m| m.role == :tool }.map(&:tool_call_id),
                 "both calls have a result, so the session can go on"
  end

  test "a message that joined before the cancel is carried into a turn of its own" do
    session = nil
    fake = start_fake_llm do |body|
      if FakeLLM.last_user_content(body) == "and the weather?"
        FakeLLM.text("sunny")
      else
        Xeno::Session.find(session.id).receive_message!("and the weather?", definition: @definition)
        CancelRunningTest.request_cancel(session)
        FakeLLM.tool_call("lookup", {}, id: "call_cancel_joined")
      end
    end
    session = open_session

    assert_equal :cancelled, run_turn(session)
    assert_equal 0, Lookup.runs
    carried = session.turns.order(:sequence).last
    assert_equal [ 2, "pending", [ "and the weather?" ] ],
                 [ carried.sequence, carried.status, carried.user_message["contents"] ]
    assert_empty session.pending_messages.reload

    assert_equal :completed, Xeno::TurnRunner.new(carried, definition: @definition).run
    assert_equal "sunny", agent_reply(session)
    assert FakeLLM.well_formed_tool_calls?(fake.requests.last)
    assert_empty session.pending_messages.reload
  end

  # RubyLLM's own check inside the call reads the flag once a second has passed since its last
  # read, so a call that outlasts that is cut short: its response is dropped.
  test "a model call that outlasts RubyLLM's poll interval is cut and settles cancelled" do
    session = nil
    fake = start_fake_llm do |_body|
      CancelRunningTest.request_cancel(session)
      sleep 1.2
      FakeLLM.tool_call("lookup", {}, id: "call_cancel_cut")
    end
    session = open_session

    assert_equal :cancelled, run_turn(session)
    assert_equal 0, Lookup.runs
    assert_equal 1, fake.requests.size
    assert_empty session.chat.messages_association.where(role: "assistant")
    assert_equal [ [ "model.settled", "cancelled" ], [ "turn.settled", "cancelled" ] ], settled(session)
  end
end
