# frozen_string_literal: true

require "test_helper"
require "socket"

# What a hung or slow server costs the rest of the process, against real servers. The hung stdio
# server reads requests and never answers; its children are counted by a marker on their command
# line. The SDK's handshake asks twice (a discovery probe, then initialize), so one connect to
# the hung server costs two read timeouts.
class ConnectionPoolTest < ActiveSupport::TestCase
  HUNG = File.expand_path("integration_scripts/mcp_hung_server.rb", __dir__)
  CHARGE = File.expand_path("integration_scripts/mcp_charge_server.rb", __dir__)
  HTTP = File.expand_path("integration_scripts/mcp_http_server.rb", __dir__)

  setup do
    @mark = "xeno_hung_#{SecureRandom.hex(4)}"
  end

  teardown do
    Xeno::Connections.pool.reset!
    system("pkill", "-9", "-f", @mark)
    if @http_pid
      Process.kill("KILL", @http_pid)
      Process.wait(@http_pid)
    end
  end

  def hung(read_timeout: 1)
    mark = @mark
    Xeno::Connection.new(:hung) do
      description "A server that never answers"
      transport :stdio, command: [ RbConfig.ruby, HUNG, mark ], read_timeout: read_timeout
    end
  end

  def healthy
    Xeno::Connection.new(:billing) do
      description "Billing system: charge cards, check status."
      transport :stdio, command: [ RbConfig.ruby, CHARGE ]
    end
  end

  def children = `pgrep -f #{@mark}`.split.size

  # The block's value and the seconds it took.
  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    value = yield
    [ value, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started ]
  end

  test "a failed connect closes the stdio child it started" do
    connection = hung
    3.times do
      assert_raises(MCP::Client::RequestHandlerError) { connection.tools }
      travel Xeno::Connections::Pool::FAILURE_TTL + 1 # past the window, so each attempt spawns
    end

    assert_equal 0, children
  end

  test "a slow server's connect does not hold up another connection's discovery" do
    slow = hung(read_timeout: 2)
    waiter = Thread.new { slow.tools rescue nil }
    sleep 0.3

    tools, cost = timed { healthy.tools }
    waiter.join
    assert_equal %w[charge explode get_status], tools.map(&:name).sort
    assert_operator cost, :<, 2.0, "the healthy discovery waited behind the hung one"
  end

  test "a dead connection costs one timeout per window: searches and calls report it at once" do
    definition = TestDefinition.new(connections: { "hung" => hung, "billing" => healthy })

    (_, first_unavailable), first_cost = timed { Xeno::Connections.search(definition, "charge") }
    (hits, unavailable), second_cost = timed { Xeno::Connections.search(definition, "charge") }
    assert_operator first_cost, :>=, 2.0
    assert_operator second_cost, :<, 0.5
    assert_equal "billing__charge", hits.first.qualified_name, "the healthy connection still answers"
    assert_equal [ "hung" ], unavailable.map { |entry| entry[:connection] }
    assert_equal first_unavailable, unavailable, "the same error, without asking the server again"

    call = Xeno::Connections::ConnectionCall.new
    call.definition = definition
    result, call_cost = timed { call.execute(tool: "hung__anything", arguments: {}) }
    assert_operator call_cost, :<, 0.5
    assert_match(/hung__anything failed: RequestHandlerError/, result[:error])

    travel Xeno::Connections::Pool::FAILURE_TTL + 1
    _, retry_cost = timed { Xeno::Connections.search(definition, "charge") }
    assert_operator retry_cost, :>=, 2.0, "the window ended: it tries again"
    assert_equal 0, children
  end

  test "transport :http bounds each request: timeout 30 and open_timeout 10 unless set" do
    defaults = Xeno::Connection.new(:docs) do
      description "Docs"
      transport :http, url: "http://127.0.0.1:9/mcp"
    end
    custom = Xeno::Connection.new(:docs) do
      description "Docs"
      transport :http, url: "http://127.0.0.1:9/mcp", timeout: 5, open_timeout: 2
    end

    options = ->(connection) { connection.send(:build_transport).send(:client).options }
    assert_equal [ 30, 10 ], options.(defaults).then { |o| [ o.timeout, o.open_timeout ] }
    assert_equal [ 5, 2 ], options.(custom).then { |o| [ o.timeout, o.open_timeout ] }
  end

  test "the HTTP timeout ends a slow call once, without sending it again" do
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    log = File.join(Dir.mktmpdir, "slow.log")
    @http_pid = Process.spawn({ "PORT" => port.to_s, "SLOW_LOG" => log }, RbConfig.ruby, HTTP, out: File::NULL, err: File::NULL)
    wait_for_port(port)
    connection = Xeno::Connection.new(:remote) do
      description "A slow HTTP server"
      transport :http, url: "http://127.0.0.1:#{port}/", timeout: 1
    end
    call = Xeno::Connections::ConnectionCall.new
    call.definition = TestDefinition.new(connections: { "remote" => connection })

    assert_equal "slept 0", call.execute(tool: "remote__slow", arguments: { "seconds" => 0 })
    result, cost = timed { call.execute(tool: "remote__slow", arguments: { "seconds" => 3 }) }

    assert_operator cost, :<, 1.8
    assert_match(/remote__slow failed: RequestHandlerError/, result[:error])
    sleep 0.3
    assert_equal [ "slow 0", "slow 3" ], File.readlines(log, chomp: true), "a timed-out call is not sent twice"
  end

  def wait_for_port(port)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED
      raise "the HTTP server did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.1
      retry
    end
  end
end
