# frozen_string_literal: true

# The companion of script/verify_upgrade.sh. `fake` serves the scripted model; `before` and
# `after` drive an app over HTTP and read its database, on either side of the upgrade.
#
#   ruby script/verify_upgrade.rb fake                          # FAKE_LLM_PORT
#   bundle exec ruby script/verify_upgrade.rb before BASE STATE # UPGRADE_DATABASE, HOOK_LOG
#   bundle exec ruby script/verify_upgrade.rb after BASE STATE
require "json"
require "net/http"

mode, BASE, STATE = ARGV

# The model's side of every session: charges need the gated charge_card tool, a booking asks a
# question, anything else is echoed. A transcript whose tool calls lack their results would be
# refused by a provider, so it is answered with a marker the assertions catch.
def reply(body)
  return FakeLLM.text("MALFORMED TRANSCRIPT") unless FakeLLM.well_formed_tool_calls?(body)

  said = FakeLLM.last_user_content(body).to_s
  result = body["messages"].last["content"] if FakeLLM.tool_result_in_current_turn?(body)
  case said
  when /\ACharge \$(\d+)/
    dollars = Integer(::Regexp.last_match(1))
    if result
      FakeLLM.text("Charged $#{dollars}.")
    else
      FakeLLM.tool_call("charge_card", { amount_cents: dollars * 100 }, id: "call_charge_#{dollars}")
    end
  when /\ABook a table/
    result ? FakeLLM.text("Booked: #{result}") : FakeLLM.tool_call("ask_question", { question: "Which day?" }, id: "call_day")
  else
    FakeLLM.text("You said: #{said}")
  end
end

def post(path, payload)
  response = Net::HTTP.post(URI("#{BASE}/agent/v1#{path}"), JSON.generate(payload), "Content-Type" => "application/json")
  raise "POST #{path}: #{response.code} #{response.body}" unless response.is_a?(Net::HTTPSuccess)

  JSON.parse(response.body)
end

def db
  @db ||= begin
    database = ENV.fetch("UPGRADE_DATABASE")
    ActiveRecord::Base.establish_connection(database.start_with?("postgres") ? database : { adapter: "sqlite3", database: database })
    ActiveRecord::Base.connection
  end
end

def rows(sql) = db.select_all(sql).to_a

def events(session)
  rows("SELECT event_type, data FROM xeno_events WHERE session_id = #{Integer(session['id'])} ORDER BY #{db.quote_column_name('index')}")
    .map { |row| [ row["event_type"], row["data"].is_a?(String) ? JSON.parse(row["data"]) : row["data"] ] }
end

def types(session) = events(session).map(&:first)

def answers(session) = events(session).filter_map { |type, data| data["content"] if type == "message.completed" }

def turn_statuses(session)
  rows("SELECT status FROM xeno_turns WHERE session_id = #{Integer(session['id'])} ORDER BY sequence").map { |row| row["status"] }
end

def waiting_action(session)
  rows("SELECT a.id FROM xeno_actions a JOIN xeno_turns t ON t.id = a.turn_id " \
       "WHERE t.session_id = #{Integer(session['id'])} AND a.status = 'pending_approval'").sole["id"]
end

def wait_for(what, timeout: Integer(ENV.fetch("WAIT_TIMEOUT", "120")))
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  until yield
    raise "FAIL: timed out after #{timeout}s waiting for #{what}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    sleep 0.3
  end
end

def check(what)
  raise "FAIL: #{what}" unless yield

  puts "ok: #{what}"
end

def start(message)
  created = post("/sessions", message: message)
  { "id" => created.fetch("session_id"), "token" => created.fetch("continuation_token") }
end

case mode
when "fake"
  require_relative "../test/support/fake_llm"
  FakeLLM.new(port: Integer(ENV.fetch("FAKE_LLM_PORT"))) { |body| reply(body) }.start
  sleep
when "before"
  require "active_record"
  sessions = {
    "idle" => start("Say hello."),
    "approval" => start("Charge $42 to my card."),
    "question" => start("Book a table for two."),
    "queued" => start("Charge $7 to my card.")
  }
  wait_for("the idle session's turn to complete") { types(sessions["idle"]).include?("turn.completed") }
  %w[approval question queued].each do |name|
    wait_for("the #{name} session to park") { types(sessions[name]).include?("session.waiting") }
  end

  queued = sessions["queued"]
  post("/sessions/#{queued['id']}/messages", message: "Thanks for waiting.", continuation_token: queued["token"])
  wait_for("the message to queue behind the parked turn") { turn_statuses(queued) == %w[waiting pending] }

  %w[approval question queued].each { |name| sessions[name]["action_id"] = waiting_action(sessions[name]) }
  check("no turn is running, so the workers can stop") do
    sessions.values.flat_map { |session| turn_statuses(session) }.none?("running")
  end
  check("the hook on turn.completed fired under 0.0.2") { File.read(ENV.fetch("HOOK_LOG")).include?("turn.completed") }
  File.write(STATE, JSON.pretty_generate(sessions))
  sessions.each { |name, session| puts "#{name}: session #{session['id']}, turns #{turn_statuses(session).inspect}" }
when "after"
  require "active_record"
  sessions = JSON.parse(File.read(STATE))
  idle, approval, question, queued = sessions.values_at("idle", "approval", "question", "queued")

  post("/sessions/#{approval['id']}/inputs", action_id: approval["action_id"], decision: "approve")
  post("/sessions/#{question['id']}/inputs", action_id: question["action_id"], answer: "Tuesday")
  post("/sessions/#{queued['id']}/inputs", action_id: queued["action_id"], decision: "approve")
  post("/sessions/#{idle['id']}/messages", message: "Say hello again.", continuation_token: idle["token"])

  sessions.each do |name, session|
    wait_for("every turn of the #{name} session to finish") do
      statuses = turn_statuses(session)
      statuses.any? && statuses.all?("completed") && types(session).last == "turn.settled"
    end
  end

  check("the approval resolved and its turn finished") { answers(approval).last == "Charged $42." }
  check("the question took its answer") { answers(question).last.to_s.include?("Tuesday") }
  check("the queued message ran after the approved charge") do
    answers(queued).last(2) == [ "Charged $7.", "You said: Thanks for waiting." ]
  end
  check("the idle session took a new message") { answers(idle).last == "You said: Say hello again." }
  check("each answer was settled under the new event names") do
    [ approval, question, queued ].all? { |session| types(session).include?("interaction.settled") }
  end
  check("the replay keeps the events written before the upgrade under their old names") do
    types(approval).include?("session.waiting") && types(approval).include?("turn.settled")
  end
  sessions.each { |name, session| puts "#{name}: #{types(session).join(' ')}" }
else
  abort "usage: verify_upgrade.rb fake | before BASE STATE | after BASE STATE"
end
