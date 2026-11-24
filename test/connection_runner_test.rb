# frozen_string_literal: true

require "test_helper"

# The full runtime arc over a REAL MCP server (the SDK-authored stdio server in
# test/integration_scripts/) — discovery, search, the approval gate under qualified names,
# exactly-once execution, auto-decisions, and error shapes.
class ConnectionRunnerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  SERVER = File.expand_path("integration_scripts/mcp_charge_server.rb", __dir__)

  setup do
    @charge_log = Tempfile.new("charges")
    ENV["XENO_TEST_CHARGE_LOG"] = @charge_log.path
  end

  teardown do
    Xeno::Connections.pool.reset!
    ENV.delete("XENO_TEST_CHARGE_LOG")
    @charge_log.close!
  end

  def billing_connection(&block)
    log_path = @charge_log.path
    Xeno::Connection.new(:billing) do
      description "Billing system: charge cards, check status."
      transport :stdio, command: [ RbConfig.ruby, SERVER ], env: { "CHARGE_LOG" => log_path }
      instance_eval(&block) if block
    end
  end

  test "a stdio server gets only what env: gives it, unless inherit_env passes the whole environment" do
    env_server = File.expand_path("integration_scripts/mcp_env_server.rb", __dir__)
    ENV["XENO_TEST_PARENT_ONLY"] = "from-parent"
    connection = ->(name, **options) do
      Xeno::Connection.new(name) do
        description "Reports the server's environment."
        transport :stdio, command: [ RbConfig.ruby, env_server ], env: { "XENO_TEST_GIVEN" => "given" }, **options
      end
    end
    isolated = connection.call(:isolated)
    inherited = connection.call(:inherited, inherit_env: true)

    assert_equal "given", isolated.call_tool("read_env", { name: "XENO_TEST_GIVEN" })
    assert_equal "(unset)", isolated.call_tool("read_env", { name: "XENO_TEST_PARENT_ONLY" })
    assert_equal "from-parent", inherited.call_tool("read_env", { name: "XENO_TEST_PARENT_ONLY" })
  ensure
    ENV.delete("XENO_TEST_PARENT_ONLY")
  end

  def definition_for(connection)
    TestDefinition.new(connections: { "billing" => connection })
  end

  def start_session(definition, message: "go")
    session = Xeno::Session.open!(message: message, definition: definition)
    [ session, session.turns.order(:sequence).last ]
  end

  def charges
    File.read(@charge_log.path).lines
  end

  test "connection_search discovers over the wire and emits connection.searched" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("found the tools")
      else
        FakeLLM.tool_call("connection_search", { query: "charge a card" }, id: "call_search_1")
      end
    end
    start_fake_llm(&script)
    definition = definition_for(billing_connection)
    session, turn = start_session(definition)

    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run

    action = turn.actions.sole
    assert_equal "completed", action.status
    result = JSON.parse(action.output["content"])
    names = result["tools"].map { |tool| tool["name"] }
    assert_includes names, "billing__charge"
    charge = result["tools"].find { |tool| tool["name"] == "billing__charge" }
    assert_equal "integer", charge.dig("parameters", "properties", "amount_cents", "type"),
                 "the server's schema passes through verbatim"

    event = session.events.find_by(event_type: "connection.searched")
    assert_equal "charge a card", event.data["query"]
    assert_includes event.data["hits"], "billing__charge"
  end

  test "a connection call parks under the qualified name, then executes exactly once on approval" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("charged!")
      else
        FakeLLM.tool_call("connection_call",
                          { tool: "billing__charge", arguments: { amount_cents: 4200 } },
                          id: "call_conn_1")
      end
    end
    start_fake_llm(&script)
    definition = definition_for(billing_connection) # approval defaults to :always
    session, turn = start_session(definition)

    assert_equal :parked, Xeno::TurnRunner.new(turn, definition: definition).run
    assert_equal [], charges, "gated remote tool must not run before approval"

    action = turn.actions.sole
    assert_equal "pending_approval", action.status
    assert_equal "billing__charge", action.tool_name, "the approval record carries the qualified name"
    assert_equal({ "amount_cents" => 4200 }, action.input, "and the model-authored arguments")

    event = session.events.find_by(event_type: "interaction.opened")
    assert_equal [ "approval", "billing__charge" ], event.data.values_at("kind", "tool")
    requested = session.events.find_by(event_type: "call.requested")
    assert_equal [ "billing__charge", { "amount_cents" => 4200 } ], requested.data.values_at("tool", "arguments"),
      "the request names the remote tool, as the action row does"

    # The fresh-process resume: nothing about the connection is serialized, so a reset pool is
    # exactly what a new worker sees. Approve and run again.
    Xeno::Connections.pool.reset!
    Xeno::Inputs.approve!(action, principal: { "user" => "tester" })
    assert_equal :completed, Xeno::TurnRunner.new(turn.reload, definition: definition).run

    assert_equal 1, charges.size, "tools/call executed exactly once, after the approval"
    assert_includes action.reload.output["content"], "mcp_ch_4200"
    final = session.chat.messages_association.order(:id).last
    assert_equal "charged!", final.content
  end

  test "approval :once asks for the first call and remembers for the second" do
    calls = 0
    script = ->(body) do
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("done")
      else
        calls += 1
        FakeLLM.tool_call("connection_call",
                          { tool: "billing__charge", arguments: { amount_cents: calls } },
                          id: "call_once_#{calls}")
      end
    end
    start_fake_llm(&script)
    definition = definition_for(billing_connection { approval :once })
    session, turn = start_session(definition)

    assert_equal :parked, Xeno::TurnRunner.new(turn, definition: definition).run
    Xeno::Inputs.approve!(turn.actions.sole, principal: { "user" => "tester" })
    assert_equal :completed, Xeno::TurnRunner.new(turn.reload, definition: definition).run
    assert_equal 1, charges.size

    session.receive_message!("charge again")
    second = session.turns.order(:sequence).last
    assert_equal :completed, Xeno::TurnRunner.new(second, definition: definition).run,
                 "the second charge is covered by the first approval"
    assert_equal 2, charges.size
  end

  test "a connection's approvers policy widens who may answer its calls" do
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("charged!")
      else
        FakeLLM.tool_call("connection_call", { tool: "billing__charge", arguments: { amount_cents: 7 } },
                          id: "call_conn_approvers")
      end
    end
    definition = definition_for(billing_connection do
      approvers ->(ctx) { ctx.tool_name == "billing__charge" && ctx.responder == { "user" => "ops" } }
    end)
    session = Xeno::Session.open!(message: "go", principal: { "user" => "alice" }, definition: definition)
    turn = session.turns.sole
    assert_equal :parked, Xeno::TurnRunner.new(turn, definition: definition).run
    action = turn.actions.sole

    assert_raises(Xeno::ResponderRefused) do
      Xeno::Inputs.approve!(action, principal: { "user" => "mallory" }, definition: definition)
    end
    Xeno::Inputs.approve!(action, principal: { "user" => "ops" }, definition: definition)
    assert_equal :completed, Xeno::TurnRunner.new(turn.reload, definition: definition).run
    assert_equal 1, charges.size
  end

  test "settling a parked connection call reports the qualified tool name" do
    start_fake_llm do |_body|
      FakeLLM.tool_call("connection_call", { tool: "billing__charge", arguments: { amount_cents: 3 } },
                        id: "call_conn_settle")
    end
    definition = definition_for(billing_connection)
    session, turn = start_session(definition)
    assert_equal :parked, Xeno::TurnRunner.new(turn, definition: definition).run

    session.settle_unanswered_tool_calls!(turn, reason: "cancelled by user")

    result = session.events.where(event_type: "call.settled").sole
    assert_equal "billing__charge", result.data["tool"], "the same name the request and the action row carry"
  end

  test "an automatic denial and its mirrored approval commit together" do
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("refused")
      else
        FakeLLM.tool_call("connection_call", { tool: "billing__charge", arguments: { amount_cents: 9 } },
                          id: "call_conn_mirror")
      end
    end
    definition = definition_for(billing_connection { approval ->(_ctx) { :deny } })
    _session, turn = start_session(definition)

    Xeno::Inputs.singleton_class.alias_method(:original_mirror_decision, :mirror_decision)
    Xeno::Inputs.define_singleton_method(:mirror_decision) { |*| raise IOError, "crash while mirroring" }
    begin
      assert_raises(IOError) { Xeno::TurnRunner.new(turn, definition: definition).run }
    ensure
      Xeno::Inputs.singleton_class.alias_method(:mirror_decision, :original_mirror_decision)
      Xeno::Inputs.singleton_class.remove_method(:original_mirror_decision)
    end
    assert_equal "pending", turn.actions.sole.status, "the denial rolled back with the mirror"

    assert_equal :completed, Xeno::TurnRunner.new(turn.reload, definition: definition).run
    action = turn.actions.sole
    assert_equal "denied", action.status
    assert_equal "denied", RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: action.tool_call_id).approval
  end

  test "an approval lambda returning :deny settles the call without a human" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("understood, not charging")
      else
        FakeLLM.tool_call("connection_call",
                          { tool: "billing__charge", arguments: { amount_cents: 999_99 } },
                          id: "call_deny_1")
      end
    end
    start_fake_llm(&script)
    connection = billing_connection do
      approval ->(ctx) { ctx.arguments["amount_cents"].to_i > 10_000 ? :deny : :approve }
    end
    definition = definition_for(connection)
    session, turn = start_session(definition)

    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run

    action = turn.actions.sole
    assert_equal "denied", action.status
    assert_equal({ "policy" => "auto" }, action.resolved_by)
    assert_equal [], charges
    assert_includes JSON.parse(action.output["content"])["reason"], "policy"

    event = session.events.find_by(event_type: "call.settled")
    assert_equal "denied", event.data["outcome"]
    assert_equal "billing__charge", event.data["tool"]
  end

  test "an approval lambda returning :approve executes without parking" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("small charge done")
      else
        FakeLLM.tool_call("connection_call",
                          { tool: "billing__charge", arguments: { amount_cents: 500 } },
                          id: "call_auto_1")
      end
    end
    start_fake_llm(&script)
    connection = billing_connection do
      approval ->(ctx) { ctx.arguments["amount_cents"].to_i > 10_000 ? :deny : :approve }
    end
    definition = definition_for(connection)
    _session, turn = start_session(definition)

    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run
    assert_equal 1, charges.size
  end

  test "a server-side raise becomes an error tool result, never a failed turn" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("that tool is broken")
      else
        FakeLLM.tool_call("connection_call", { tool: "billing__explode", arguments: {} },
                          id: "call_boom_1")
      end
    end
    start_fake_llm(&script)
    definition = definition_for(billing_connection { approval :never })
    _session, turn = start_session(definition)

    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run

    action = turn.actions.sole
    assert_equal "completed", action.status, "the error is a readable result, not an exception"
    assert_includes action.output["content"], "billing__explode failed"
  end

  test "an unreachable server becomes an error tool result" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("cannot reach billing")
      else
        FakeLLM.tool_call("connection_call", { tool: "billing__charge", arguments: {} },
                          id: "call_down_1")
      end
    end
    start_fake_llm(&script)
    connection = Xeno::Connection.new(:billing) do
      description "Billing, but the command does not exist"
      transport :stdio, command: [ "/nonexistent/mcp-server" ]
      approval :never
    end
    definition = definition_for(connection)
    _session, turn = start_session(definition)

    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run
    assert_includes turn.actions.sole.output["content"], "failed"
  end

  test "question turns and authored tools are untouched when connections are declared" do
    script = ->(body) do
      if FakeLLM.tool_result?(body)
        FakeLLM.text("ok")
      else
        FakeLLM.tool_call("get_weather", { city: "Lima" }, id: "call_w_1")
      end
    end
    start_fake_llm(&script)
    weather = Class.new(Xeno::Tool) do
      def self.tool_name = "get_weather"
      description "Weather."
      parameter :city, description: "City"
      def execute(city:) = { city: city, condition: "Sunny" }
    end
    definition = TestDefinition.new(tools: { "get_weather" => weather },
                                    connections: { "billing" => billing_connection })
    _session, turn = start_session(definition)

    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run
    assert_equal "get_weather", turn.actions.sole.tool_name
  end
end
