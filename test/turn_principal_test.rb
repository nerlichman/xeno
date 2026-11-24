# frozen_string_literal: true

require "test_helper"

# A turn runs as the sender of the message that started it. Its tools and approval policies see
# that principal and only it answers the turn's approvals; the session's principal stays the
# owner that HTTP routes authorize against.
class TurnPrincipalTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  ALICE = { "user" => "alice" }.freeze
  BOB = { "user" => "bob" }.freeze
  CAROL = { "user" => "carol" }.freeze

  class WhoAmI < Xeno::Tool
    description "Reports who the call runs as."

    class << self
      attr_accessor :seen, :policy_saw
    end

    approval(lambda do |ctx|
      WhoAmI.policy_saw = ctx.principal
      false
    end)

    def execute
      WhoAmI.seen = { "principal" => principal, "session" => session.principal }
      { ok: true }
    end
  end

  class Gated < Xeno::Tool
    description "Needs approval."
    approval :always

    def execute
      { ok: true }
    end
  end

  def script(tool)
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("done")
      elsif FakeLLM.last_user_content(body).to_s.start_with?("use")
        FakeLLM.tool_call(tool, {}, id: "call_tp_#{SecureRandom.hex(4)}")
      else
        FakeLLM.text("hello")
      end
    end
  end

  def run_turn(turn, definition)
    Xeno::TurnRunner.new(Xeno::Turn.find(turn.id), definition: definition).run
  end

  test "the first turn runs as the principal the session opened with" do
    start_fake_llm { |_body| FakeLLM.text("ok") }
    session = Xeno::Session.open!(message: "hi", principal: ALICE, definition: TestDefinition.new)
    assert_equal ALICE, session.turns.sole.principal
  end

  test "a follow-up turn runs as its sender: tools and approval lambdas see them, the session keeps its owner" do
    script("who_am_i")
    WhoAmI.seen = WhoAmI.policy_saw = nil
    definition = TestDefinition.new(tools: { "who_am_i" => WhoAmI })
    session = Xeno::Session.open!(message: "hi", principal: ALICE, definition: definition)
    assert_equal :completed, run_turn(session.turns.sole, definition)

    turn = session.receive_message!("use the tool", principal: BOB)
    assert_equal BOB, turn.principal
    assert_equal :completed, run_turn(turn, definition)
    assert_equal({ "principal" => BOB, "session" => ALICE }, WhoAmI.seen)
    assert_equal BOB, WhoAmI.policy_saw
  end

  test "an approval belongs to the turn's sender: they answer it, the session's owner cannot" do
    script("gated")
    definition = TestDefinition.new(tools: { "gated" => Gated })
    session = Xeno::Session.open!(message: "hi", principal: ALICE, definition: definition)
    run_turn(session.turns.sole, definition)

    turn = session.receive_message!("use it", principal: BOB)
    assert_equal :parked, run_turn(turn, definition)
    action = turn.actions.sole
    assert_equal BOB, action.requester

    assert_raises(Xeno::ResponderRefused) { Xeno::Inputs.approve!(action, principal: ALICE, definition: definition) }
    assert_equal "pending_approval", action.reload.status
    Xeno::Inputs.approve!(action, principal: BOB, definition: definition)
    assert_equal :completed, run_turn(turn, definition)
    assert_equal BOB, action.reload.resolved_by
  end

  test "messages queued behind a turn fold per sender, each run becoming a turn under its sender" do
    start_fake_llm { |_body| FakeLLM.text("ok") }
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "first", principal: ALICE, definition: definition)
    first = session.turns.sole

    [ [ "b1", BOB ], [ "b2", BOB ], [ "c1", CAROL ], [ "b3", BOB ] ].each do |text, sender|
      assert_nil session.receive_message!(text, principal: sender)
    end
    assert_equal [ BOB, BOB, CAROL, BOB ], session.pending_messages.order(:id).map(&:principal)

    assert_equal :completed, run_turn(first, definition)
    staged = session.turns.where.not(id: first.id).order(:sequence)
    assert_equal [ [ BOB, %w[b1 b2] ], [ CAROL, %w[c1] ], [ BOB, %w[b3] ] ],
      staged.map { |turn| [ turn.principal, turn.user_message["contents"] ] }
  end

  test "migrating gives turns and queued messages written before it their session's principal" do
    start_fake_llm { |_body| FakeLLM.text("ok") }
    session = Xeno::Session.open!(message: "first", principal: ALICE, definition: TestDefinition.new)
    turn = session.turns.sole
    queued = session.pending_messages.create!(payload: { "content" => "later" })
    turn.update_columns(principal: nil)
    other = Xeno::Session.open!(message: "single tenant", definition: TestDefinition.new)

    migration = Dir[Xeno::Engine.root.join("db/migrate/*_add_principal_to_xeno_turns_and_pending_messages.rb")].sole
    require migration
    ActiveRecord::Migration.suppress_messages { AddPrincipalToXenoTurnsAndPendingMessages.new.migrate(:up) }

    assert_equal ALICE, turn.reload.principal
    assert_equal ALICE, queued.reload.principal
    assert_nil other.turns.sole.principal
  end
end

# Each door records the sender of the messages it delivers.
class TurnPrincipalDoorsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  AUTH = { "Authorization" => "Bearer test-key" }.freeze

  teardown do
    Xeno.config.authenticate = nil
    ENV.delete("XENO_DEV_ROUTES")
  end

  test "an HTTP follow-up runs as the authenticated principal" do
    Xeno.config.authenticate = ->(request) { request.headers["Authorization"] == AUTH["Authorization"] && { "user" => "api-client" } }
    start_fake_llm { |_body| FakeLLM.text("ok") }

    post "/agent/v1/sessions", params: { message: "hi" }, as: :json, headers: AUTH
    body = JSON.parse(response.body)
    perform_enqueued_jobs
    post "/agent/v1/sessions/#{body['session_id']}/messages",
      params: { message: "again", continuation_token: body["continuation_token"] }, as: :json, headers: AUTH

    turn = Xeno::Turn.find(JSON.parse(response.body)["turn_id"])
    assert_equal({ "user" => "api-client" }, turn.principal)
  end

  test "a dev UI follow-up runs as the dev UI's principal" do
    ENV["XENO_DEV_ROUTES"] = "1"
    start_fake_llm { |_body| FakeLLM.text("ok") }
    perform_enqueued_jobs { post "/agent/dev/sessions", params: { message: "hi" } }
    session = Xeno::Session.order(:id).last

    perform_enqueued_jobs { post "/agent/dev/sessions/#{session.id}/messages", params: { message: "again" } }
    assert_equal [ { "user" => "dev-ui" } ] * 2, session.turns.order(:sequence).map(&:principal)
  end
end
