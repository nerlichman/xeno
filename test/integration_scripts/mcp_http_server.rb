# frozen_string_literal: true

# A Streamable HTTP MCP server for connection tests, authored with the SDK the client wraps and
# served by Puma on PORT. slow sleeps the seconds it is given; crash exits the server mid-call,
# without answering. Each call appends a line to SLOW_LOG.
require "mcp"
require "puma"
require "puma/configuration"
require "puma/launcher"

class SlowTool < MCP::Tool
  tool_name "slow"
  description "Sleeps for the given seconds, then answers."
  input_schema(properties: { seconds: { type: "number" } }, required: [ "seconds" ])

  def self.call(seconds:, server_context: nil)
    File.open(ENV.fetch("SLOW_LOG"), "a") { |f| f.puts("slow #{seconds}") } if ENV["SLOW_LOG"]
    sleep(seconds)
    MCP::Tool::Response.new([ { type: "text", text: "slept #{seconds}" } ])
  end
end

class CrashTool < MCP::Tool
  tool_name "crash"
  description "Exits the server mid-call, without answering."

  def self.call(server_context: nil)
    File.open(ENV.fetch("SLOW_LOG"), "a") { |f| f.puts("crash") } if ENV["SLOW_LOG"]
    exit!(1)
  end
end

server = MCP::Server.new(name: "xeno_test_http", version: "0.0.1", tools: [ SlowTool, CrashTool ])
transport = MCP::Server::Transports::StreamableHTTPTransport.new(server)
server.transport = transport

config = Puma::Configuration.new do |c|
  c.bind "tcp://127.0.0.1:#{Integer(ENV.fetch('PORT'))}"
  c.app ->(env) { transport.call(env) }
  c.workers 0
  c.threads 1, 4
  c.log_requests false
  c.quiet
end
Puma::Launcher.new(config).run
