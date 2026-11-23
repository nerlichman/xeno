# frozen_string_literal: true

# A real MCP stdio server with one tool, read_env, that reports a variable from the server
# process's environment — so tests can see what a connection hands its child. Run as a child
# process: ruby mcp_env_server.rb
require "mcp"

class ReadEnvTool < MCP::Tool
  tool_name "read_env"
  description "Return one environment variable of the server process, or (unset)."
  input_schema(properties: { name: { type: "string" } }, required: [ "name" ])

  def self.call(name:, server_context: nil)
    MCP::Tool::Response.new([ { type: "text", text: ENV.fetch(name, "(unset)") } ])
  end
end

server = MCP::Server.new(name: "xeno_test_env", version: "0.0.1", tools: [ ReadEnvTool ])
MCP::Server::Transports::StdioTransport.new(server).open
