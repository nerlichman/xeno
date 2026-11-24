# frozen_string_literal: true

require "test_helper"

# Two connections racing on one session, on Postgres. One side stops inside its critical
# section, right before the write that acts on what it read; the other side then runs until it
# finishes or waits on a row lock; then the first side goes on. Holding the session row lock, the
# first side always makes the other wait, so each race has one outcome, asserted here.
class LockRaceTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  REQUESTER = { "user" => "ana" }.freeze

  class Gated < Xeno::Tool
    description "Needs approval."
    approval :always

    def execute = { ok: true }
  end

  # Stops the thread that armed it before the first SQL statement the block accepts, until
  # released. Every other thread runs on.
  class Stop
    def initialize(&match)
      @match = match
      @reached = Queue.new
      @go = Queue.new
    end

    def arm! = @thread = Thread.current

    def start(_name, _id, payload)
      return unless Thread.current.equal?(@thread)

      binds = payload[:type_casted_binds]
      binds = binds.call if binds.respond_to?(:call)
      return unless @match.call(payload[:sql], Array(binds))

      @thread = nil
      @reached << true
      @go.pop
    end

    def finish(*) = nil

    def reached?(timeout) = @reached.pop(timeout: timeout)

    def release! = @go << true
  end

  setup do
    skip "two-connection races need Postgres row locks; SQLite runs one writer at a time" unless
      ActiveRecord::Base.connection.adapter_name.match?(/postg/i)

    @definition = TestDefinition.new(tools: { "gated" => Gated })
    @sessions = []
  end

  teardown do
    @sessions.each do |session|
      Xeno::Session.find(session.id).destroy
      Xeno::Chat.find(session.chat_id).destroy
    end
  end

  # Completing takes the session row lock before it looks for joined messages.
  test "a message that arrives while the turn completes waits, then starts a turn of its own" do
    fake = start_fake_llm { |_body| FakeLLM.text("first answer") }
    session, turn = open_session

    runner, message = race(
      -> { run_turn(turn) },
      -> { receive(session, "one more thing") },
      stop: status_update("xeno_turns", "completed")
    )

    assert_equal [ :ok, :completed ], runner
    assert_equal :ok, message.first, message.last.inspect
    assert_equal 2, message.last.sequence, "the message joined a turn that was completing"
    assert_nil session.events.where(event_type: "message.received").order(:index).last.data["joined"]
    assert_empty session.pending_messages.reload
    assert_equal 1, fake.requests.size
    assert_second_side_waited
  end

  # Parking takes the session row lock before it looks for joined messages.
  test "a message from the requester that arrives while the turn parks withdraws what it asks" do
    start_fake_llm do |body|
      FakeLLM.last_user_content(body) == "never mind" ? FakeLLM.text("dropped it") : FakeLLM.tool_call("gated", {}, id: "call_race_park")
    end
    session, turn = open_session

    runner, message = race(
      -> { run_turn(turn) },
      -> { receive(session, "never mind") },
      stop: status_update("xeno_turns", "waiting")
    )

    assert_equal [ :ok, :parked ], runner
    assert_equal :ok, message.first, message.last.inspect
    action = turn.actions.sole
    assert_equal "denied", action.status, "the turn parked on a prompt the message should have withdrawn"
    assert action.output["withdrawn"]
    assert_equal :completed, run_turn(turn)
    assert_equal "dropped it", agent_reply(session)
    assert_second_side_waited
  end

  # Resolving re-reads the action under its row lock.
  test "an approve word and a click on the same approval settle it once" do
    session, _turn, action = park_session

    word, click = race(
      -> { receive(session, "approve") },
      -> { Xeno::Inputs.deny!(Xeno::Action.find(action.id), principal: REQUESTER, definition: @definition) },
      stop: status_update("xeno_actions", "approved")
    )

    assert_equal :ok, word.first, word.last.inspect
    assert_equal :raised, click.first, "the click settled an approval the word had already settled"
    assert_match(/not awaiting input/, click.last.message)
    assert_equal "approved", action.reload.status
    assert_equal [ "approved" ], outcomes(session, "interaction.settled")
    assert_second_side_waited
  end

  # Resolving takes the session row lock first, as reset does.
  test "an approval racing a reset lands first, and the reset settles the call" do
    session, turn, action = park_session

    answer, reset = race(
      -> { Xeno::Inputs.approve!(Xeno::Action.find(action.id), principal: REQUESTER, definition: @definition) },
      -> { Xeno::Session.find(session.id).finish!("completed") },
      stop: status_update("xeno_actions", "approved")
    )

    assert_equal [ :ok, :ok ], [ answer.first, reset.first ], [ answer.last, reset.last ].inspect
    assert_equal [ "completed", "cancelled", "denied" ],
                 [ session.reload.status, turn.reload.status, action.reload.status ]
    assert_equal [ "approved" ], outcomes(session, "interaction.settled")
    assert_second_side_waited
  end

  # Parking takes the session row lock first, as reset does.
  test "a park racing a reset commits first, and the reset cancels the parked turn" do
    start_fake_llm { |_body| FakeLLM.tool_call("gated", {}, id: "call_race_reset") }
    session, turn = open_session

    runner, reset = race(
      -> { run_turn(turn) },
      -> { Xeno::Session.find(session.id).finish!("completed") },
      stop: status_update("xeno_turns", "waiting")
    )

    assert_equal [ :ok, :parked ], runner
    assert_equal :ok, reset.first, reset.last.inspect
    assert_equal [ "completed", "cancelled", "denied" ],
                 [ session.reload.status, turn.reload.status, turn.actions.sole.status ],
                 "the park reopened a session the reset had closed"
    assert_second_side_waited
  end

  private

  # Runs +first+ until +stop+ stops it, then +second+ until it finishes or waits on a lock, then
  # lets +first+ go on. Each side runs on its own thread and connection; returns their outcomes as
  # [:ok, value] or [:raised, error].
  def race(first, second, stop:)
    threads = []
    ActiveSupport::Notifications.subscribed(stop, "sql.active_record") do
      threads << side { stop.arm!; first.call }
      assert stop.reached?(10), -> { "the first side never reached its stop: #{threads.first.value.inspect}" }

      pid = Queue.new
      threads << side { pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()"); second.call }
      @second_waited = wait_for_lock_or_finish(threads.last, pid.pop)
      stop.release!
      threads.map(&:value)
    ensure
      stop.release!
      threads.each { |thread| thread.join(10) }
    end
  end

  def side
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        [ :ok, yield ]
      rescue StandardError => e
        [ :raised, e ]
      end
    end
  end

  # True when the thread waits on a lock, false when it finished first.
  def wait_for_lock_or_finish(thread, pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    loop do
      return true if waiting_on_lock?(pid)
      return false unless thread.alive?

      flunk "the second side neither finished nor waited" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.005
    end
  end

  # Last in each test, after the outcome: the race went through the lock.
  def assert_second_side_waited
    assert @second_waited, "the second side never waited on the first side's lock"
  end

  def waiting_on_lock?(pid)
    ActiveRecord::Base.uncached do
      ActiveRecord::Base.connection.select_value(
        "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}"
      ) == "Lock"
    end
  end

  # Stops before the UPDATE that sets +table+'s status to +status+.
  def status_update(table, status)
    Stop.new { |sql, binds| sql.start_with?(%(UPDATE "#{table}" SET "status" = $1)) && binds.first == status }
  end

  def open_session
    session = Xeno::Session.open!(message: "go", principal: REQUESTER, definition: @definition)
    @sessions << session
    [ session, session.turns.sole ]
  end

  def park_session
    start_fake_llm do |body|
      FakeLLM.tool_result_in_current_turn?(body) ? FakeLLM.text("done") : FakeLLM.tool_call("gated", {}, id: "call_race_input")
    end
    session, turn = open_session
    assert_equal :parked, run_turn(turn)
    [ session, turn, turn.actions.sole ]
  end

  def run_turn(turn)
    Xeno::TurnRunner.new(Xeno::Turn.find(turn.id), definition: @definition).run
  end

  def receive(session, text)
    Xeno::Session.find(session.id).receive_message!(text, principal: REQUESTER, definition: @definition)
  end
end
