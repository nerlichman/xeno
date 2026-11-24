# frozen_string_literal: true

# A park that dies partway, made real: a Slack session's turn parks on the dummy's
# charge_card approval, and the process SIGKILLs itself at one point of the park.
#
#   CRASH_AT=waiting_event:  inside the park, as session.waiting is about to be written
#   CRASH_AT=delivery:       after the park committed, as the Slack card is about to be posted
#
# ENV: FAKE_LLM_URL, FAKE_SLACK_URL, CRASH_AT, THREAD_TS

Xeno.definition # registers the dummy's Slack channel

case ENV.fetch("CRASH_AT")
when "waiting_event"
  Xeno::Event.singleton_class.prepend(Module.new do
    def append!(session, event_type, data = {})
      Process.kill("KILL", Process.pid) if event_type == "session.waiting"
      super
    end
  end)
when "delivery"
  Xeno::Channels.registry.fetch(:slack).define_singleton_method(:deliver_input_request) do |*|
    Process.kill("KILL", Process.pid)
  end
else
  abort "unknown CRASH_AT"
end

session = Xeno::Session.open!(
  message: "Please charge $42.", channel: "slack",
  principal: { "type" => "slack", "user_id" => "U7", "team_id" => "T1", "channel_id" => "CPARK" },
  continuation_token: "slack:CPARK:#{ENV.fetch('THREAD_TS')}"
)
puts "SESSION_ID=#{session.id}"
$stdout.flush
Xeno::TurnJob.perform_now(session.turns.sole.id)
puts "UNREACHABLE: the kill must land inside the park"
