# frozen_string_literal: true

require "test_helper"
require "socket"

# What a hung, slow or broken server costs the rest of the process, and how a call to it ends,
# against real servers. The hung stdio server reads requests and never answers; its children are
# counted by a marker on their command line. The SDK's handshake asks twice (a discovery probe,
# then initialize), so one connect to the hung server costs two read timeouts.
class ConnectionPoolTest < ActiveSupport::TestCase
  HUNG = File.expand_path("integration_scripts/mcp_hung_server.rb", __dir__)
  CHARGE = File.expand_path("integration_scripts/mcp_charge_server.rb", __dir__)
  HTTP = File.expand_path("integration_scripts/mcp_http_server.rb", __dir__)
  SLOW = File.expand_path("integration_scripts/mcp_slow_server.rb", __dir__)

  setup do
    @mark = "xeno_hung_#{SecureRandom.hex(4)}"
    @log = File.join(Dir.mktmpdir, "calls.log")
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

  def slow(read_timeout: 1, concurrent: false)
    mark = @mark
    env = { "SLOW_LOG" => @log }
    env["CONCURRENT"] = "1" if concurrent
    Xeno::Connection.new(:remote) do
      description "A server whose calls are slow or never come back"
      transport :stdio, command: [ RbConfig.ruby, SLOW, mark ], env: env, read_timeout: read_timeout
      approval :never
    end
  end

  def calls = File.exist?(@log) ? File.readlines(@log, chomp: true) : []

  def children = `pgrep -f #{@mark}`.split.size

  # The block's value and the seconds it took.
  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    value = yield
    [ value, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started ]
  end

  # The block on a thread of its own, whose value is the block's result or the error it raised.
  def in_thread(&block)
    Thread.new do
      block.call
    rescue StandardError => e
      e
    end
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
    connection = http_server(timeout: 1)
    call = Xeno::Connections::ConnectionCall.new
    call.definition = TestDefinition.new(connections: { "remote" => connection })

    assert_equal "slept 0", call.execute(tool: "remote__slow", arguments: { "seconds" => 0 })
    error, cost = timed do
      assert_raises(Xeno::OutcomeUnknown) { call.execute(tool: "remote__slow", arguments: { "seconds" => 3 }) }
    end

    assert_operator cost, :<, 1.8
    assert_instance_of Faraday::TimeoutError, error.cause.original_error
    sleep 0.3
    assert_equal [ "slow 0", "slow 3" ], calls, "a timed-out call is not sent twice"
  end

  test "a stdio call that times out ends interrupted: the model reads that it may still be running" do
    session, action = run_call(slow, "remote__slow", { "seconds" => 3 })

    assert_equal "interrupted", action.status
    assert_equal Xeno::Action::INTERRUPTED_RESULT, session.chat.messages_association.where(role: "tool").sole.content
    assert_match(/may still be running/, Xeno::Action::INTERRUPTED_RESULT)
    settled = session.events.where(event_type: "call.settled").sole.data
    assert_equal [ "remote__slow", "interrupted" ], settled.values_at("tool", "outcome")
    assert_match(/Timed out/, settled["error"])
    assert_equal [ "slow 3" ], calls, "a timed-out call is not sent twice"
  end

  test "a call cut off by its server's exit ends with its outcome unknown and is never sent again" do
    assert_raises(Xeno::OutcomeUnknown) { slow.call_tool("crash", {}) }
    assert_equal [ "crash" ], calls, "stdio: the call was not sent to a fresh server"

    File.delete(@log)
    assert_raises(Xeno::OutcomeUnknown) { http_server.call_tool("crash", {}) }
    assert_equal [ "crash" ], calls, "HTTP: the broken call was not retried"
  end

  test "an HTTP 5xx ends with the call's outcome unknown: it is not sent again" do
    error = assert_raises(Xeno::OutcomeUnknown) { http_server.call_tool("gateway_error", {}) }

    assert_instance_of Faraday::ServerError, error.cause.original_error
    assert_equal [ "gateway_error" ], calls, "the call may have run behind the proxy"
  end

  test "a stdio call that never reached its server, whose child had died, is sent once to a fresh one" do
    connection = slow
    first = connection.call_tool("slow", { "seconds" => 0 })
    system("pkill", "-9", "-f", @mark)
    sleep 0.1 while children.positive?

    second = connection.call_tool("slow", { "seconds" => 0 })
    assert_match(/\Aslept 0 in \d+\z/, second)
    refute_equal first, second, "a fresh child answered"
    assert_equal [ "slow 0", "slow 0" ], calls
  end

  test "a stdio call that timed out closes its server: the next call gets a fresh one" do
    connection = slow
    first = connection.call_tool("slow", { "seconds" => 0 })
    assert_raises(Xeno::OutcomeUnknown) { connection.call_tool("slow", { "seconds" => 3 }) }

    answer, cost = timed { connection.call_tool("slow", { "seconds" => 0 }) }
    assert_match(/\Aslept 0 in \d+\z/, answer, "it answered instead of waiting behind the hung call")
    refute_equal first, answer, "from a fresh child"
    assert_operator cost, :<, 1.0
    assert_equal 1, children, "the timed-out child was closed"
  end

  test "calls on one stdio connection take turns: the second waits for the first, and each gets its own answer" do
    connection = slow(read_timeout: 3, concurrent: true)
    connection.call_tool("slow", { "seconds" => 0 })

    first = in_thread { connection.call_tool("slow", { "seconds" => 1 }) }
    sleep 0.2
    second = in_thread { timed { connection.call_tool("slow", { "seconds" => 0 }) } }

    assert first.join(8) && second.join(8), "a call never came back"
    answer, waited = second.value
    assert_match(/\Aslept 1 in \d+\z/, first.value)
    assert_match(/\Aslept 0 in \d+\z/, answer)
    assert_operator waited, :>=, 0.6, "the second call was sent while the first still waited for its answer"
    assert_equal [ "slow 0", "slow 1", "slow 0" ], calls
  end

  test "a call waiting for a busy stdio connection gives up after its read timeout, without being sent" do
    call = Xeno::Connections::ConnectionCall.new
    call.definition = TestDefinition.new(connections: { "remote" => slow })
    call.execute(tool: "remote__slow", arguments: { "seconds" => 0 })

    first = in_thread { call.execute(tool: "remote__slow", arguments: { "seconds" => 3 }) }
    sleep 0.2
    result, cost = timed { call.execute(tool: "remote__slow", arguments: { "seconds" => 0 }) }

    assert_match(/\Aremote__slow failed: .*this call was not sent/, result[:error])
    assert_operator cost, :<, 1.6, "it waited one read timeout"
    assert first.join(8), "the first call never came back"
    assert_instance_of Xeno::OutcomeUnknown, first.value
    assert_equal [ "slow 0", "slow 3" ], calls, "the waiting call never reached the server"
  end

  test "a stdio call whose stream is closed under it ends with its outcome unknown" do
    connection = slow(read_timeout: 5)
    connection.call_tool("slow", { "seconds" => 0 })

    first = in_thread { connection.call_tool("slow", { "seconds" => 2 }) }
    sleep 0.3
    Xeno::Connections.pool.drop(connection.name)

    assert first.join(8), "the call never came back"
    assert_instance_of Xeno::OutcomeUnknown, first.value
    assert_match(/closed/, first.value.message)
    assert_equal [ "slow 0", "slow 2" ], calls
  end

  test "dropping a client the pool has since replaced leaves the replacement in place" do
    connection = slow
    connection.call_tool("slow", { "seconds" => 0 })
    stale = Xeno::Connections.pool.client(connection)
    Xeno::Connections.pool.drop(connection.name)
    current = Xeno::Connections.pool.client(connection)

    Xeno::Connections.pool.drop(connection.name, stale)
    assert_same current, Xeno::Connections.pool.client(connection)
    assert_match(/\Aslept 0 in \d+\z/, connection.call_tool("slow", { "seconds" => 0 }))
  end

  test "calls on one HTTP connection run side by side" do
    connection = http_server(timeout: 5)
    connection.call_tool("slow", { "seconds" => 0 })

    answers, cost = timed do
      [ 1, 1 ].map { |seconds| in_thread { connection.call_tool("slow", { "seconds" => seconds }) } }.map(&:value)
    end

    assert_equal [ "slept 1", "slept 1" ], answers
    assert_operator cost, :<, 1.8, "the second call waited for the first"
  end

  test "a hung server's connect fails within connect_timeout, though the handshake asks twice" do
    mark = @mark
    stdio = Xeno::Connection.new(:hung) do
      description "A server that never answers"
      transport :stdio, command: [ RbConfig.ruby, HUNG, mark ], read_timeout: 5, connect_timeout: 1
    end
    listener = TCPServer.new("127.0.0.1", 0)
    held = []
    acceptor = Thread.new { loop { held << listener.accept } }
    http = Xeno::Connection.new(:mute) do
      description "An HTTP server that accepts and never answers"
      transport :http, url: "http://127.0.0.1:#{listener.addr[1]}/", timeout: 5, connect_timeout: 1
    end

    [ stdio, http ].each do |connection|
      error, cost = timed { assert_raises(MCP::Client::RequestHandlerError) { connection.tools } }
      assert_operator cost, :<, 1.6, "#{connection.name}: one connect_timeout, not two read timeouts"
      assert_match(/Timed out connecting after 1 seconds/, error.message)
    end
    assert_equal 0, children
  ensure
    acceptor&.kill
    held&.each(&:close)
    listener&.close
  end

  # Runs one turn whose model calls +tool+ once through connection_call.
  def run_call(connection, tool, arguments)
    start_fake_llm do |body|
      next FakeLLM.text("done") if FakeLLM.tool_result?(body)

      FakeLLM.tool_call("connection_call", { tool: tool, arguments: arguments }, id: "call_remote_1")
    end
    definition = TestDefinition.new(connections: { connection.name => connection })
    session = Xeno::Session.open!(message: "go", definition: definition)
    turn = session.turns.sole
    assert_equal :completed, Xeno::TurnRunner.new(turn, definition: definition).run
    [ session, turn.actions.sole ]
  end

  def http_server(timeout: 30)
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    @http_pid = Process.spawn({ "PORT" => port.to_s, "SLOW_LOG" => @log }, RbConfig.ruby, HTTP, out: File::NULL, err: File::NULL)
    wait_for_port(port)
    Xeno::Connection.new(:remote) do
      description "A slow HTTP server"
      transport :http, url: "http://127.0.0.1:#{port}/", timeout: timeout
    end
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
