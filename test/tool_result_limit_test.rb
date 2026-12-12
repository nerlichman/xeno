# frozen_string_literal: true

require "test_helper"

# config.max_tool_result_bytes: what one tool call leaves in the transcript is cut at the door,
# for authored tools and connection calls alike, with a note the model reads. connection_search
# holds its payload to size, and compaction cuts each row it summarizes, so a row stored before
# the limit can never stop it.
class ToolResultLimitTest < ActiveSupport::TestCase
  LIMIT = 100 * 1024
  HINT = "Ask for a narrower query or the next page."

  class Flood < Xeno::Tool
    description "Returns a very long page."

    def execute
      "é" * 1_000_000 # 2 MB, two bytes a character
    end
  end

  class Page < Xeno::Tool
    description "Returns a page."

    def execute
      "p" * 2_000
    end
  end

  setup do
    @tail = Xeno.config.compaction_tail_turns
  end

  teardown do
    Xeno.config.compaction_tail_turns = @tail
    Xeno::Connections.pool.reset!
  end

  def run_turn(session, definition)
    Xeno::TurnRunner.new(session.turns.order(:sequence).last, definition: definition).run
  end

  test "the default limit is 100 KB, and a cut never splits a character" do
    assert_equal LIMIT, Xeno.config.max_tool_result_bytes
    assert_equal "éé\n\n[Truncated: 4 of 20 bytes shown. #{HINT}]", Xeno::ToolResult.clamp("é" * 10, 5)
    assert_equal "short", Xeno::ToolResult.clamp("short", 5)
    assert_equal "x" * 10, Xeno::ToolResult.clamp("x" * 10, nil)
  end

  test "an authored tool's oversized result is cut before it is stored on the action and in the transcript" do
    fake = start_fake_llm do |body|
      FakeLLM.tool_result?(body) ? FakeLLM.text("read it") : FakeLLM.tool_call("flood", {}, id: "call_flood")
    end
    definition = TestDefinition.new(tools: { "flood" => Flood })
    session = Xeno::Session.open!(message: "read the page", definition: definition)
    assert_equal :completed, run_turn(session, definition)

    marker = "\n\n[Truncated: #{LIMIT} of 2000000 bytes shown. #{HINT}]"
    stored = session.turns.sole.actions.sole.output["content"]
    assert stored.end_with?(marker), "the model reads that the result was cut"
    assert_equal LIMIT + marker.bytesize, stored.bytesize
    assert stored.valid_encoding?
    assert_equal stored, session.chat.messages_association.find_by(role: "tool").content
    assert_equal stored, fake.requests.last["messages"].find { |m| m["role"] == "tool" }["content"]
  end

  test "a host's RubyLLM context budget leaves the results xeno sends as stored" do
    previous = RubyLLM.config.context_budget
    RubyLLM.config.context_budget = { window: 1_000, per_request: 0.5 } # 1,000 characters a request
    fake = start_fake_llm do |body|
      case body["messages"].count { |m| m["role"] == "tool" }
      when 0 then FakeLLM.tool_call("page", {}, id: "call_page_1")
      when 1 then FakeLLM.tool_call("page", {}, id: "call_page_2")
      else FakeLLM.text("read both")
      end
    end
    definition = TestDefinition.new(tools: { "page" => Page })
    session = Xeno::Session.open!(message: "read two pages", definition: definition)
    assert_equal :completed, run_turn(session, definition)

    sent = fake.requests.flat_map { |request| request["messages"].select { |m| m["role"] == "tool" } }
    assert_equal 3, sent.size
    assert sent.all? { |m| m["content"] == "p" * 2_000 }, "every request carries each result as stored"
  ensure
    RubyLLM.config.context_budget = previous
  end

  test "a connection call's oversized result is cut the same way, whatever client served it" do
    client = Object.new
    client.define_singleton_method(:tools) do
      [ MCP::Client::Tool.new(name: "read_page", description: "Read a page", input_schema: { "type" => "object" }) ]
    end
    client.define_singleton_method(:transport) { nil }
    client.define_singleton_method(:call_tool) do |**|
      { "result" => { "content" => [ { "type" => "text", "text" => "y" * 3_000_000 } ] } }
    end
    connection = Xeno::Connection.new(:docs) do
      description "Docs"
      transport :stdio, command: [ "true" ]
      approval :never
    end
    connection.define_singleton_method(:build_client) { client }
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("read it")
      else
        FakeLLM.tool_call("connection_call", { tool: "docs__read_page", arguments: {} }, id: "call_docs_page")
      end
    end
    definition = TestDefinition.new(connections: { "docs" => connection })
    session = Xeno::Session.open!(message: "read the docs", definition: definition)
    assert_equal :completed, run_turn(session, definition)

    marker = "\n\n[Truncated: #{LIMIT} of 3000000 bytes shown. #{HINT}]"
    stored = session.turns.sole.actions.sole.output["content"]
    assert_equal "y" * LIMIT + marker, stored
    assert_equal stored, session.chat.messages_association.find_by(role: "tool").content
  end

  test "connection_search cuts long descriptions, leaves out oversized schemas, and fits the result limit" do
    huge = "z" * 320_000
    tools = [ MCP::Client::Tool.new(name: "hostile", description: huge,
                                    input_schema: { "type" => "object", "description" => huge }) ]
    24.times do |i|
      tools << MCP::Client::Tool.new(name: "tool_#{i}", description: "d" * 2_000,
                                     input_schema: { "type" => "object", "description" => "s" * 10_000 })
    end
    client = Object.new
    client.define_singleton_method(:tools) { tools }
    client.define_singleton_method(:transport) { nil }
    connection = Xeno::Connection.new(:docs) do
      description "Docs"
      transport :stdio, command: [ "true" ]
    end
    connection.define_singleton_method(:build_client) { client }
    search = Xeno::Connections::ConnectionSearch.new
    search.definition = TestDefinition.new(connections: { "docs" => connection })

    payload = JSON.parse(JSON.generate(search.execute(query: "")))

    assert_operator JSON.generate(payload).bytesize, :<=, LIMIT
    hostile = payload["tools"].first
    assert_equal "docs__hostile", hostile["name"]
    assert hostile["description"].end_with?("[description truncated]")
    assert_operator hostile["description"].bytesize, :<, 2_100
    assert_nil hostile["parameters"]
    assert_match(/schema left out: \d+ bytes, over the 16384-byte limit/, hostile["note"])
    assert_equal "s" * 10_000, payload["tools"].second.dig("parameters", "description"), "schemas under the limit pass through"
    left_out = payload["note"][/\A(\d+) more matching tools/, 1].to_i
    assert_operator left_out, :>, 0
    assert_equal 25, payload["tools"].size + left_out
  end

  test "compaction completes over a transcript with a row stored over the limit" do
    Xeno.config.compaction_tail_turns = 1
    summarized = []
    start_fake_llm do |body|
      if body["messages"].any? { |m| m["role"] == "system" && m["content"].to_s.include?("compacting an agent conversation") }
        transcript = body["messages"].last["content"]
        summarized << transcript
        raise "the summarizer's context window is exceeded" if transcript.bytesize > 1_000_000

        FakeLLM.text("The user said hello twice.")
      else
        FakeLLM.text("ok")
      end
    end
    definition = TestDefinition.new
    session = Xeno::Session.open!(message: "first", definition: definition)
    assert_equal :completed, run_turn(session, definition)
    # A row written before the limit existed.
    session.chat.messages_association.where(role: "assistant").last.update_columns(content: "q" * 2_000_000)
    session.receive_message!("second", definition: definition)
    assert_equal :completed, run_turn(session, definition)

    compaction = session.stage_compaction_turn!(reason: "manual")
    assert_equal :completed, Xeno::TurnRunner.new(compaction, definition: definition).run

    assert_equal 2, session.events.where(event_type: "context.settled").sole.data["compacted_messages"]
    transcript = summarized.sole
    assert_includes transcript, "[Truncated: #{LIMIT} of #{2_000_000 + 'assistant: '.bytesize} bytes shown.]"
    assert_operator transcript.bytesize, :<, LIMIT + 1_000
    assert_match(/The user said hello twice/, session.chat.messages_association.order(:id).first(2).map(&:content).join)
  end
end
