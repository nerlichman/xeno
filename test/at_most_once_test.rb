# frozen_string_literal: true

require "test_helper"

# A tool call that started never runs again. The runner marks the action running, fenced on the
# claim, just before the body; a replay or a settle that finds the mark without a result records
# the call as interrupted, and the model reads that its outcome is unknown.
class AtMostOnceTest < ActiveSupport::TestCase
  # Stands in for the process dying inside a tool body: nothing in the runner rescues it, so the
  # rows are left as a kill leaves them.
  class Crash < Exception; end # rubocop:disable Lint/InheritException

  class Charge < Xeno::Tool
    description "Charges the card."
    parameter :amount, type: :integer, description: "Cents"

    class << self
      attr_accessor :executions, :crash
    end

    def execute(amount:)
      Charge.executions += 1
      raise Crash if Charge.crash

      { charged: amount }
    end
  end

  class GatedCharge < Charge
    approval :once
  end

  class Reclaimed < Xeno::Tool
    description "Its approval lambda hands the turn to another runner."
    approval(lambda do |ctx|
      Xeno::Turn.where(id: ctx.turn.id).update_all("claim_token = claim_token + 1")
      false
    end)

    def execute
      Charge.executions += 1
      { ok: true }
    end
  end

  setup do
    Charge.executions = 0
    Charge.crash = false
  end

  def run_turn(turn, definition)
    Xeno::TurnRunner.new(Xeno::Turn.find(turn.id), definition: definition).run
  end

  def crash_inside(turn, definition)
    Charge.crash = true
    assert_raises(Crash) { run_turn(turn, definition) }
    Charge.crash = false
    turn.update_columns(heartbeat_at: 1.hour.ago) # the dead worker's claim goes stale
  end

  def charge_once_fake
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("checked first")
      else
        FakeLLM.tool_call("charge", { amount: 4200 }, id: "call_amo_#{SecureRandom.hex(4)}")
      end
    end
  end

  test "a call that started and recorded no result never runs again: the replay reads it as interrupted" do
    charge_once_fake
    definition = TestDefinition.new(tools: { "charge" => Charge })
    session = Xeno::Session.open!(message: "charge me", definition: definition)
    turn = session.turns.sole

    crash_inside(turn, definition)
    action = turn.actions.sole
    assert_equal "running", action.status, "the start mark commits before the body"

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, Charge.executions, "a started call must never run again"
    action.reload
    assert_equal "interrupted", action.status
    assert_equal Xeno::Action::INTERRUPTED_RESULT, action.output["content"]
    assert_match(/outcome is unknown/, session.chat.messages_association.where(role: "tool").sole.content)
    assert_equal [ "interrupted" ], outcomes(session, "call.settled")
    assert_equal "checked first", agent_reply(session)
  end

  test "an approved call that started is neither run nor asked again, and its approval still counts" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_count(body) >= 2
        FakeLLM.text("done")
      else
        FakeLLM.tool_call("gated_charge", { amount: 100 }, id: "call_amo_gated_#{FakeLLM.tool_result_count(body)}")
      end
    end
    definition = TestDefinition.new(tools: { "gated_charge" => GatedCharge })
    session = Xeno::Session.open!(message: "charge me twice", definition: definition)
    turn = session.turns.sole

    assert_equal :parked, run_turn(turn, definition)
    first = turn.actions.sole
    Xeno::Inputs.approve!(first, principal: { "user" => "approver" })
    crash_inside(turn, definition)
    assert_equal "running", first.reload.status

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 2, Charge.executions, "the crashed body once, then the second call"
    first.reload
    assert_equal "interrupted", first.status
    assert_equal({ "user" => "approver" }, first.resolved_by, "the approval stays on record")
    assert_equal "completed", turn.actions.order(:id).last.status
    assert_equal 1, session.events.where(event_type: "interaction.opened").count,
      "the interrupted call is not asked again, and :once counts its approval for the next call"
  end

  test "settling a turn whose call started records the call as interrupted, not denied" do
    charge_once_fake
    definition = TestDefinition.new(tools: { "charge" => Charge })
    session = Xeno::Session.open!(message: "charge me", definition: definition)
    turn = session.turns.sole
    crash_inside(turn, definition)

    turn.update_columns(attempts: Xeno.config.max_turn_attempts)
    assert_nil Xeno::Turn.find(turn.id).claim!, "the poison guard fails the turn and settles its calls"

    assert_equal "failed", turn.reload.status
    assert_equal "interrupted", turn.actions.sole.status
    assert_equal Xeno::Action::INTERRUPTED_RESULT, session.chat.messages_association.where(role: "tool").sole.content
    assert_equal [ "interrupted" ], outcomes(session, "call.settled")
    assert_equal [ "failed" ], outcomes(session, "turn.settled")
    assert_equal 1, Charge.executions
  end

  test "the start mark is fenced: a runner that lost its claim never starts the body" do
    start_fake_llm { |_body| FakeLLM.tool_call("reclaimed", {}, id: "call_amo_fenced") }
    definition = TestDefinition.new(tools: { "reclaimed" => Reclaimed })
    session = Xeno::Session.open!(message: "go", definition: definition)
    turn = session.turns.sole

    assert_equal :fenced, run_turn(turn, definition)
    assert_equal 0, Charge.executions, "the body never ran"
    assert_equal "pending", turn.actions.sole.status, "no start mark from a fenced runner"
  end
end
