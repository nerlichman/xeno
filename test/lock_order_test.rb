# frozen_string_literal: true

require "test_helper"

# Resolving an input, parking, steering a parked turn and reset all write the session, its
# turns and their actions. Each takes the session row first, so two of them racing on one
# session queue behind each other instead of deadlocking. Only Postgres takes row locks.
class LockOrderTest < ActiveSupport::TestCase
  class Gated < Xeno::Tool
    description "Needs approval."
    approval :always

    def execute = { ok: true }
  end

  setup do
    skip "row locks are Postgres-only" unless ActiveRecord::Base.connection.adapter_name.match?(/postg/i)

    start_fake_llm do |body|
      FakeLLM.tool_result?(body) ? FakeLLM.text("done") : FakeLLM.tool_call("gated", {}, id: "call_lock_order")
    end
    @definition = TestDefinition.new(tools: { "gated" => Gated })
    @session = Xeno::Session.open!(message: "go", principal: { "user" => "ana" }, definition: @definition)
    @turn = @session.turns.sole
  end

  def statements
    sql = []
    record = ->(*, payload) { sql << payload[:sql] }
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") { yield }
    sql
  end

  def first_index(sql, pattern)
    sql.index { |statement| statement.match?(pattern) } || flunk("no statement matched #{pattern.inspect}")
  end

  test "parking locks the session before it marks the turn waiting" do
    sql = statements { assert_equal :parked, Xeno::TurnRunner.new(@turn, definition: @definition).run }

    assert_operator first_index(sql, /FROM "xeno_sessions".*FOR UPDATE/m), :<,
                    first_index(sql, /UPDATE "xeno_turns" SET .*"status" = /m)
  end

  test "resolving an input locks the session before the action" do
    Xeno::TurnRunner.new(@turn, definition: @definition).run
    action = @turn.actions.sole

    sql = statements { Xeno::Inputs.approve!(action, principal: { "user" => "ana" }, definition: @definition) }

    assert_operator first_index(sql, /FROM "xeno_sessions".*FOR UPDATE/m), :<,
                    first_index(sql, /FROM "xeno_actions".*FOR UPDATE/m)
  end

  test "steering a parked turn locks the session before it settles the actions" do
    Xeno::TurnRunner.new(@turn, definition: @definition).run

    sql = statements { @session.reload.steer!("instead", definition: @definition) }

    assert_operator first_index(sql, /FROM "xeno_sessions".*FOR UPDATE/m), :<,
                    first_index(sql, /UPDATE "xeno_actions"/)
  end
end
