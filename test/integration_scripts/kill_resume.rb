# frozen_string_literal: true

# Runs inside the dummy app via `bin/rails runner` — one phase per process.
#
#   MODE=park:   opens a session and runs its turn. Prints TURN_ID first. WINDOW picks where the
#                process SIGKILLs itself:
#                  body      (default) inside kill_bomb's body, after record_alpha was recorded
#                  returned  after kill_bomb's body returned, before its result commits
#                  approved  the turn parks on gated_bomb instead; nothing dies in this phase
#   MODE=resume: a genuinely fresh process claims the turn and runs it. With DISARM=1 nothing
#                dies and a stale claim is taken over at once; without it, WINDOW=approved kills
#                the process inside the approved gated_bomb's body.
#
# Every bomb body that starts appends "bomb ran" to the counter file, so a re-run shows.
#
# ENV: FAKE_LLM_URL, COUNTER_FILE, MODE, WINDOW, TURN_ID (resume), DISARM (resume)

require Rails.root.join("../support/test_definition").to_s

RubyLLM.configure { |c| c.ollama_api_base = ENV.fetch("FAKE_LLM_URL") }

WINDOW = ENV.fetch("WINDOW", "body")
DISARMED = ENV["DISARM"] == "1"

def log_run(line)
  File.open(ENV.fetch("COUNTER_FILE"), "a") { |f| f.puts(line) }
end

class RecordAlpha < Xeno::Tool
  description "Records an execution to the counter file."
  parameter :note, description: "Note to record"

  def execute(note:)
    log_run("executed #{note}")
    { ok: true }
  end
end

class KillBomb < Xeno::Tool
  description "Kills the current process unless disarmed."

  def execute
    log_run("bomb ran")
    return { disarmed: true } if DISARMED

    Process.kill("KILL", Process.pid) unless WINDOW == "returned"
    { returned: true }
  end
end

class GatedBomb < KillBomb
  description "Kills the current process unless disarmed; needs approval."
  approval :always
end

# The instrumentation span closes once the body has returned and before the result is written.
if WINDOW == "returned" && !DISARMED
  ActiveSupport::Notifications.subscribe("xeno.action") do |*, payload|
    Process.kill("KILL", Process.pid) if payload[:tool] == "kill_bomb"
  end
end

definition = TestDefinition.new(tools: {
  "record_alpha" => RecordAlpha, "kill_bomb" => KillBomb, "gated_bomb" => GatedBomb
})

case ENV.fetch("MODE")
when "park"
  session = Xeno::Session.open!(message: "record something, then explode", definition: definition)
  turn = session.turns.order(:sequence).last
  puts "TURN_ID=#{turn.id}"
  $stdout.flush

  result = Xeno::TurnRunner.new(turn, definition: definition).run
  puts "RESULT=#{result}"
  exit(WINDOW == "approved" ? 0 : 2) # anything but a park should have died
when "resume"
  Xeno.config.turn_stale_after = 0 if DISARMED
  turn = Xeno::Turn.find(Integer(ENV.fetch("TURN_ID")))
  result = Xeno::TurnRunner.new(turn, definition: definition).run
  turn.reload
  final = turn.session.chat.messages_association.order(:id).last
  puts "RESULT=#{result} STATUS=#{turn.status}"
  puts "FINAL=#{final.content}"
else
  abort "unknown MODE"
end
