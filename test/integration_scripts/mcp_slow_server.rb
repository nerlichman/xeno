# frozen_string_literal: true

# An MCP stdio server for tests of calls that do not come back. slow sleeps the seconds it is
# given, then answers with the server's pid; crash exits mid-call without answering. Each call
# appends a line to SLOW_LOG. Any arguments are ignored: tests pass a marker to find the process by.
# With CONCURRENT set, each request is answered on a thread of its own, so a short call sent after a
# long one is answered first.
require "mcp"

def log(line)
  File.open(ENV.fetch("SLOW_LOG"), "a") { |f| f.puts(line) }
end

class SlowTool < MCP::Tool
  tool_name "slow"
  description "Sleeps for the given seconds, then answers with the server's pid."
  input_schema(properties: { seconds: { type: "number" } }, required: [ "seconds" ])

  def self.call(seconds:, server_context: nil)
    log("slow #{seconds}")
    sleep(seconds)
    MCP::Tool::Response.new([ { type: "text", text: "slept #{seconds} in #{Process.pid}" } ])
  end
end

class CrashTool < MCP::Tool
  tool_name "crash"
  description "Exits the server mid-call, without answering."

  def self.call(server_context: nil)
    log("crash")
    exit!(1)
  end
end

server = MCP::Server.new(name: "xeno_test_slow", version: "0.0.1", tools: [ SlowTool, CrashTool ])
transport = MCP::Server::Transports::StdioTransport.new(server)
if ENV["CONCURRENT"]
  session = MCP::ServerSession.new(server: server, transport: transport)
  writes = Mutex.new
  $stdin.each_line do |line|
    Thread.new do
      response = session.handle_json(line.strip)
      writes.synchronize { transport.send_response(response) } if response
    end
  end
else
  transport.open
end
