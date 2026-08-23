# frozen_string_literal: true

# A real MCP stdio server for connection tests, authored with the same SDK the client wraps.
# Three tools: charge (writes CHARGE_LOG so tests can prove exactly-once execution across a
# park), get_status (safe read), and explode (raises server-side — the SDK turns that into a
# protocol error, not an isError result). Run as a child process: ruby mcp_charge_server.rb
require "mcp"
require "json"

class ChargeTool < MCP::Tool
  tool_name "charge"
  description "Charge the customer's card on file. Irreversible."
  input_schema(
    properties: { amount_cents: { type: "integer", description: "Amount to charge in cents" } },
    required: [ "amount_cents" ]
  )

  def self.call(amount_cents:, server_context: nil)
    if (log = ENV["CHARGE_LOG"])
      File.open(log, "a") { |f| f.puts("charged #{amount_cents} by pid #{Process.pid}") }
    end
    MCP::Tool::Response.new([ {
      type: "text",
      text: { status: "succeeded", charge_id: "mcp_ch_#{amount_cents}" }.to_json
    } ])
  end
end

class GetStatusTool < MCP::Tool
  tool_name "get_status"
  description "Return the billing system status."

  def self.call(server_context: nil)
    MCP::Tool::Response.new([ { type: "text", text: "all systems operational" } ])
  end
end

class ExplodeTool < MCP::Tool
  tool_name "explode"
  description "Always raises server-side."

  def self.call(server_context: nil)
    raise "the server blew up"
  end
end

server = MCP::Server.new(
  name: "xeno_test_billing", version: "0.0.1",
  tools: [ ChargeTool, GetStatusTool, ExplodeTool ]
)
MCP::Server::Transports::StdioTransport.new(server).open
