# frozen_string_literal: true

require "test_helper"

# Steering: a message from the turn's requester joins the turn at its next model call — same
# turn, no cancel, executing tools finish first. On a parked turn it withdraws what is still
# unanswered and the turn resumes with it. Anyone else's message, or one sent with steer: false,
# waits for the turn to end and becomes a turn of its own, under its sender.
class SteeringTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  ALICE = { "user" => "alice" }.freeze
  BOB = { "user" => "bob" }.freeze

  class Gated < Xeno::Tool
    description "Needs approval."
    approval :always

    class << self
      attr_accessor :runs
    end

    def execute
      Gated.runs += 1
      { ok: true }
    end
  end

  class Other < Gated
    description "Also needs approval."
  end

  # Sends a message to its own session from inside the running turn.
  class Messenger < Xeno::Tool
    description "Sends a message mid-turn."

    class << self
      attr_accessor :message, :options
    end

    def execute
      session.receive_message!(Messenger.message, **Messenger.options)
      { sent: true }
    end
  end

  setup do
    Gated.runs = 0
    Messenger.options = {}
  end

  def run_turn(turn, definition)
    Xeno::TurnRunner.new(Xeno::Turn.find(turn.id), definition: definition).run
  end

  def user_rows(session)
    session.chat.messages_association.where(role: "user").order(:id).pluck(:content)
  end

  def messenger_fake
    start_fake_llm do |body|
      if FakeLLM.last_user_content(body) == "say STEERED"
        FakeLLM.text("STEERED, as asked")
      elsif FakeLLM.tool_result?(body)
        FakeLLM.text("finished the first thing")
      else
        FakeLLM.tool_call("messenger", {}, id: "call_steer_#{SecureRandom.hex(4)}")
      end
    end
  end

  test "the requester's message joins the running turn at the next model call: same turn, no cancel" do
    fake = messenger_fake
    Messenger.message = "say STEERED"
    definition = TestDefinition.new(tools: { "messenger" => Messenger })
    session = Xeno::Session.open!(message: "start something long", principal: ALICE, definition: definition)
    turn = session.turns.sole

    assert_equal :completed, run_turn(turn, definition)

    assert_equal 1, session.turns.count, "no second turn"
    assert_equal 2, turn.reload.steps_count, "the joined message shares the turn's step budget"
    assert_equal [ "start something long", "say STEERED" ], user_rows(session)
    assert_equal %w[tool user], fake.requests.last["messages"].last(2).map { |m| m["role"] },
      "the executing tool finished and kept its result before the message went in"
    assert_equal "STEERED, as asked", agent_reply(session)
    received = session.events.where(event_type: "message.received").order(:index).last.data
    assert_equal({ "content" => "say STEERED", "turn_id" => turn.id, "joined" => true }, received)
    assert_equal [ "completed" ], outcomes(session, "turn.settled"), "nothing was cancelled"
    assert_equal 0, session.pending_messages.count
  end

  test "anyone else's message waits for the turn to end and becomes a turn of its own, under its sender" do
    messenger_fake
    Messenger.message = "say STEERED"
    Messenger.options = { principal: BOB }
    definition = TestDefinition.new(tools: { "messenger" => Messenger })
    session = Xeno::Session.open!(message: "start something long", principal: ALICE, definition: definition)
    turn = session.turns.sole

    assert_equal :completed, run_turn(turn, definition)
    assert_equal "finished the first thing", agent_reply(session), "the running turn never saw it"
    assert session.events.where(event_type: "message.received").order(:index).last.data["queued"]

    second = session.turns.order(:sequence).last
    refute_equal turn.id, second.id
    assert_equal BOB, second.principal
    assert_equal [ "say STEERED" ], second.user_message["contents"]
    assert_equal :completed, run_turn(second, definition)
    assert_equal "STEERED, as asked", agent_reply(session)
  end

  test "steer: false makes even the requester's message wait for the next turn" do
    messenger_fake
    Messenger.message = "say STEERED"
    Messenger.options = { steer: false }
    definition = TestDefinition.new(tools: { "messenger" => Messenger })
    session = Xeno::Session.open!(message: "start something long", principal: ALICE, definition: definition)
    turn = session.turns.sole

    assert_equal :completed, run_turn(turn, definition)
    assert_equal "finished the first thing", agent_reply(session)
    second = session.turns.order(:sequence).last
    assert_equal [ ALICE, [ "say STEERED" ] ], [ second.principal, second.user_message["contents"] ]
  end

  test "a message to a turn that has not started is added to it, not swapped in" do
    fake = start_fake_llm { |body| FakeLLM.text("answer to #{FakeLLM.last_user_content(body)}") }
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "the old plan", principal: ALICE, definition: definition)
    turn = session.turns.sole

    assert_equal turn, session.receive_message!("and the new plan", definition: definition)
    assert_equal :completed, run_turn(turn, definition)

    assert_equal 1, session.turns.count
    assert_equal [ "the old plan", "and the new plan" ],
      fake.requests.sole["messages"].select { |m| m["role"] == "user" }.map { |m| m["content"] },
      "one model call reads both messages"
  end

  test "a message that joins while the final answer is produced gets one more model call in the same turn" do
    session_id = nil
    sent = false
    start_fake_llm do |body|
      if FakeLLM.last_user_content(body) == "and one more thing"
        FakeLLM.text("second answer")
      else
        Xeno::Session.find(session_id).receive_message!("and one more thing", principal: ALICE) unless sent
        sent = true
        FakeLLM.text("first answer")
      end
    end
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "hi", principal: ALICE, definition: definition)
    session_id = session.id
    turn = session.turns.sole

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, session.turns.count
    assert_equal %w[first\ answer second\ answer],
      session.events.where(event_type: "message.completed").order(:index).map { |e| e.data["content"] }
    assert_equal %w[system user assistant user assistant], session.chat.messages_association.order(:id).pluck(:role)
  end

  test "a message that joins right before the turn completes is answered in that turn, not stranded" do
    start_fake_llm do |body|
      FakeLLM.text(FakeLLM.last_user_content(body) == "one more" ? "second answer" : "first answer")
    end
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "hi", principal: ALICE, definition: definition)
    runner = Xeno::TurnRunner.new(session.turns.sole, definition: definition)
    late = Module.new do
      define_method(:complete_turn) do
        unless @sent_late
          @sent_late = true
          Xeno::Session.find(session.id).receive_message!("one more", principal: ALICE)
        end
        super()
      end
    end
    runner.singleton_class.prepend(late)

    assert_equal :completed, runner.run
    assert_equal 1, session.turns.count, "the late message joined the same turn"
    assert_equal "second answer", agent_reply(session)
    assert_equal 0, session.pending_messages.count
  end

  def park_two(definition_tools = { "gated" => Gated, "other" => Other }, principal: ALICE)
    fake = start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        results = body["messages"].select { |m| m["role"] == "tool" }.map { |m| JSON.parse(m["content"]) }
        FakeLLM.text("read #{results.size} results and: #{FakeLLM.last_user_content(body)}")
      else
        FakeLLM.tool_call([ [ "gated", {}, "call_park_a_#{SecureRandom.hex(3)}" ],
                            [ "other", {}, "call_park_b_#{SecureRandom.hex(3)}" ] ])
      end
    end
    definition = TestDefinition.new(tools: definition_tools)
    session = Xeno::Session.open!(message: "do both", principal: principal, definition: definition)
    turn = session.turns.sole
    assert_equal :parked, run_turn(turn, definition)
    [ fake, definition, session, turn ]
  end

  test "on a parked turn the requester's message withdraws what is unanswered and the same turn resumes with it" do
    fake, definition, session, turn = park_two
    first, second = turn.actions.order(:id)
    Xeno::Inputs.approve!(first, principal: ALICE, definition: definition)

    joined = nil
    assert_enqueued_with(job: Xeno::TurnJob, args: [ turn.id ]) do
      joined = session.receive_message!("forget the other one", definition: definition)
    end
    assert_equal turn, joined
    assert_equal "pending", turn.reload.status, "the turn resumes, no new turn"
    assert_equal "running", session.reload.status

    assert_equal "approved", first.reload.status, "an answered approval keeps its answer"
    assert_equal "denied", second.reload.status
    assert_nil second.resolved_by, "withdrawn, not answered by anyone"

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, Gated.runs, "the approved call ran; the withdrawn one did not"
    assert_equal 1, session.turns.count
    tool_rows = session.chat.messages_association.where(role: "tool").order(:id).map { |m| JSON.parse(m.content) }
    assert tool_rows.last["withdrawn"], "the model reads why the call did not run"
    assert_equal "read 2 results and: forget the other one", agent_reply(session)
    assert fake.requests.all? { |r| FakeLLM.well_formed_tool_calls?(r) }

    assert_equal %w[completed withdrawn], outcomes(session, "call.settled")
    settled = session.events.where(event_type: "interaction.settled").order(:index).map(&:data)
    assert_equal [ [ "approved", ALICE ], [ "withdrawn", nil ] ], settled.map { |d| d.values_at("outcome", "responder") }
    assert session.events.where(event_type: "message.received").order(:index).last.data["joined"]
  end

  test "on a parked turn anyone else's message waits, and the approval stays open" do
    _fake, definition, session, turn = park_two

    assert_nil session.receive_message!("what's going on?", principal: BOB, definition: definition)

    assert_equal %w[pending_approval pending_approval], turn.actions.order(:id).pluck(:status)
    assert_equal "waiting", turn.reload.status
    staged = session.turns.order(:sequence).last
    assert_equal [ BOB, [ "what's going on?" ] ], [ staged.principal, staged.user_message["contents"] ]
    assert staged.transcript_deferred?
  end

  test "an approve or deny word answers the oldest open approval for the requester; anyone else's waits" do
    _fake, definition, session, turn = park_two
    first, second = turn.actions.order(:id)

    assert_nil session.receive_message!("approve", principal: BOB, definition: definition)
    assert_equal %w[pending_approval pending_approval], [ first.reload.status, second.reload.status ]

    assert_equal turn, session.receive_message!("Approve ", definition: definition)
    assert_equal [ "approved", ALICE ], [ first.reload.status, first.resolved_by ]
    assert_equal "waiting", turn.reload.status, "one word answers one approval"

    session.receive_message!("deny", definition: definition)
    assert_equal [ "denied", ALICE ], [ second.reload.status, second.resolved_by ]
    assert_equal({ "denied" => true, "reason" => "denied by user" }, JSON.parse(second.output["content"]))
    assert_equal "pending", turn.reload.status

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, Gated.runs
    assert_equal "read 2 results and: do both", agent_reply(session), "an answer is not a message"
    assert_equal %w[completed denied], outcomes(session, "call.settled")
    settled = session.events.where(event_type: "interaction.settled").order(:index).map(&:data)
    assert_equal [ [ "approved", ALICE ], [ "denied", ALICE ] ], settled.map { |d| d.values_at("outcome", "responder") }
  end

  test "an approval answers to its option id, its label or its number, any case and surrounding whitespace" do
    [ "approve", "APPROVE", " Approve\n", "1", " 1 " ].each do |text|
      assert_equal "approved", Xeno::Inputs.match_decision(text), text.inspect
    end
    [ "deny", "Deny", "dEnY ", "2", "\t2" ].each do |text|
      assert_equal "denied", Xeno::Inputs.match_decision(text), text.inspect
    end
    [ *%w[approved yes y ok 👍 denied no n reject rejected 👎], "0", "3", "approve!", "approve it", "" ].each do |text|
      assert_nil Xeno::Inputs.match_decision(text), text.inspect
    end
  end

  test "a number answers an approval: 1 approves and 2 denies" do
    _fake, definition, session, turn = park_two
    first, second = turn.actions.order(:id)

    assert_equal turn, session.receive_message!("1", definition: definition)
    assert_equal [ "approved", ALICE ], [ first.reload.status, first.resolved_by ]
    session.receive_message!(" 2 ", definition: definition)
    assert_equal [ "denied", ALICE ], [ second.reload.status, second.resolved_by ]
    refute second.output["withdrawn"], "a denial, not a withdrawal"

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 1, Gated.runs
    assert_equal "read 2 results and: do both", agent_reply(session), "an answer is not a message"
  end

  test "a word that names no option is an ordinary message: the requester's yes withdraws the approvals" do
    fake, definition, session, turn = park_two

    assert_equal turn, session.receive_message!("yes", definition: definition)
    actions = turn.actions.order(:id).to_a
    assert_equal %w[denied denied], actions.map(&:status)
    assert(actions.all? { |action| action.output["withdrawn"] })

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 0, Gated.runs, "a withdrawn approval never runs"
    assert_equal "read 2 results and: yes", agent_reply(session), "the model reads the word as a message"
    assert_equal "yes", FakeLLM.last_user_content(fake.requests.last)
    assert_equal %w[withdrawn withdrawn], outcomes(session, "interaction.settled")
  end

  test "a parked question takes the requester's free text as its answer; a choice question it doesn't match is withdrawn" do
    start_fake_llm do |body|
      if FakeLLM.last_user_content(body) == "neither, thanks"
        FakeLLM.text("fine, no day then")
      elsif FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("noted: #{body['messages'].select { |m| m['role'] == 'tool' }.last['content']}")
      elsif FakeLLM.last_user_content(body) == "pick"
        FakeLLM.tool_call("ask_question", { question: "Which day?", choices: %w[Monday Tuesday] }, id: "call_q_choice")
      else
        FakeLLM.tool_call("ask_question", { question: "Which colour?" }, id: "call_q_free")
      end
    end
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "ask", principal: ALICE, definition: definition)
    turn = session.turns.sole
    assert_equal :parked, run_turn(turn, definition)

    assert_equal turn, session.receive_message!("blue", definition: definition)
    question = turn.actions.sole
    assert_equal [ "completed", { "answer" => "blue" } ], [ question.reload.status, JSON.parse(question.output["content"]) ]
    assert session.events.where(event_type: "message.received").none? { |event| event.data["content"] == "blue" },
      "an answer is not a message"
    assert_equal :completed, run_turn(turn, definition)

    second = session.receive_message!("pick", definition: definition)
    assert_equal :parked, run_turn(second, definition)
    choice = second.actions.sole
    session.receive_message!("neither, thanks", definition: definition)
    assert_equal "denied", choice.reload.status
    assert JSON.parse(choice.output["content"])["withdrawn"]
    assert_equal :completed, run_turn(second, definition)
    assert_equal [ "ask", "pick", "neither, thanks" ], user_rows(session)
  end

  test "a message that joined while the turn ran withdraws the approval the turn then asks for, instead of parking" do
    session_id = nil
    fake = start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("ok: #{FakeLLM.last_user_content(body)}")
      else
        Xeno::Session.find(session_id).receive_message!("actually, don't", principal: ALICE)
        FakeLLM.tool_call("gated", {}, id: "call_join_then_park")
      end
    end
    definition = TestDefinition.new(tools: { "gated" => Gated })
    session = Xeno::Session.open!(message: "do it", principal: ALICE, definition: definition)
    session_id = session.id
    turn = session.turns.sole

    assert_equal :completed, run_turn(turn, definition)
    assert_equal 0, Gated.runs
    action = turn.actions.sole
    assert_equal "denied", action.status
    assert JSON.parse(action.output["content"])["withdrawn"]
    refute session.events.exists?(event_type: "turn.paused"), "the turn never parked"
    assert_equal "ok: actually, don't", agent_reply(session)
    assert fake.requests.all? { |r| FakeLLM.well_formed_tool_calls?(r) }
  end
end

# The steer flag over HTTP.
class SteeringHttpTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    Xeno.config.authenticate = ->(request) do
      request.headers["Authorization"] == "Bearer test-key" && { "user" => "api-client" }
    end
  end

  teardown do
    Xeno.config.authenticate = nil
  end

  AUTH = { "Authorization" => "Bearer test-key" }.freeze

  def say(session_id, token, message, **params)
    post "/agent/v1/sessions/#{session_id}/messages",
      params: { message: message, continuation_token: token, **params }, as: :json, headers: AUTH
    assert_response :accepted
    JSON.parse(response.body)
  end

  test "a message joins the active turn by default, and steer: false makes it wait" do
    start_fake_llm { |body| FakeLLM.text("answer to #{FakeLLM.last_user_content(body)}") }
    post "/agent/v1/sessions", params: { message: "first" }, as: :json, headers: AUTH
    body = JSON.parse(response.body)
    turn = Xeno::Session.find(body["session_id"]).turns.sole

    assert_equal({ "session_id" => body["session_id"], "queued" => false, "turn_id" => turn.id, "joined" => true },
      say(body["session_id"], body["continuation_token"], "second"))
    assert_equal({ "session_id" => body["session_id"], "queued" => true },
      say(body["session_id"], body["continuation_token"], "third", steer: false))
  end

  test "a message to a parked turn withdraws its approval and the turn resumes" do
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("new thing done")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_http_steer_#{SecureRandom.hex(4)}")
      end
    end

    post "/agent/v1/sessions", params: { message: "charge me" }, as: :json, headers: AUTH
    body = JSON.parse(response.body)
    session = Xeno::Session.find(body["session_id"])
    perform_enqueued_jobs
    assert_equal "waiting", session.reload.status

    reply = perform_enqueued_jobs { say(session.id, body["continuation_token"], "do the other thing instead") }
    assert reply["joined"]

    turn = session.turns.sole
    assert_equal "completed", turn.reload.status
    assert_equal "denied", turn.actions.sole.status
    refute File.exist?(charge_log), "a withdrawn approval never runs"
    assert_equal "new thing done", session.chat.messages_association.order(:id).last.content
  ensure
    ENV.delete("CHARGE_LOG")
  end

  test "a message that says approve answers a parked approval, and one that says deny denies it" do
    charge_log = File.join(Dir.mktmpdir, "charges.txt")
    ENV["CHARGE_LOG"] = charge_log
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("done: #{body['messages'].select { |m| m['role'] == 'tool' }.last['content']}")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 4200 }, id: "call_http_word_#{SecureRandom.hex(4)}")
      end
    end

    post "/agent/v1/sessions", params: { message: "charge me" }, as: :json, headers: AUTH
    body = JSON.parse(response.body)
    session = Xeno::Session.find(body["session_id"])
    perform_enqueued_jobs
    first = session.turns.sole

    reply = perform_enqueued_jobs { say(session.id, body["continuation_token"], "approve") }
    assert_equal [ first.id, true ], reply.values_at("turn_id", "joined")
    action = first.actions.order(:id).first
    assert_equal [ "completed", { "user" => "api-client" } ], [ action.status, action.resolved_by ]
    assert_equal [ "charged 4200" ], File.readlines(charge_log, chomp: true)
    assert session.events.where(event_type: "message.received").none? { |event| event.data["content"] == "approve" },
      "an answer is not a message"

    perform_enqueued_jobs { say(session.id, body["continuation_token"], "charge me again") }
    second = session.turns.order(:sequence).last
    assert_equal "waiting", second.reload.status
    perform_enqueued_jobs { say(session.id, body["continuation_token"], "Deny") }
    denied = second.actions.sole
    assert_equal [ "denied", { "user" => "api-client" } ], [ denied.status, denied.resolved_by ]
    refute denied.output["withdrawn"], "a denial, not a withdrawal"
    assert_equal "completed", second.reload.status
    assert_equal 1, File.readlines(charge_log).size, "the denied charge never ran"
  ensure
    ENV.delete("CHARGE_LOG")
  end
end
