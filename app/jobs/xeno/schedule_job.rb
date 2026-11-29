# frozen_string_literal: true

module Xeno
  # Fires one scheduled run: a fire-and-forget task-mode session under the app principal, enqueued
  # by Solid Queue recurring entries or the dev dispatch endpoint. A schedule with a +deliver_to+
  # target records it on the session, and the run's final answer is posted there.
  #
  # At-least-once safe: queues redeliver, and recurring dedup covers only the enqueue. The dedup row
  # claims this job_id in the same transaction that opens the session, so a redelivered tick can
  # never double-open — it re-enqueues the recorded turn instead.
  class ScheduleJob < ApplicationJob # :nodoc:
    queue_as :default

    discard_on ArgumentError

    DEDUP_SCOPE = "schedule_run".freeze

    def perform(name)
      definition = Xeno.definition
      schedule = definition.schedules[name]
      raise ArgumentError, "unknown schedule: #{name}" unless schedule

      turn = nil
      claimed = Session.transaction do
        Dedup.claim(DEDUP_SCOPE, job_id, metadata: { "schedule" => name }).tap do |row|
          next unless row

          session = Session.open!(
            message: schedule.prompt,
            channel: "schedule",
            principal: { "type" => "app", "schedule" => name },
            definition: definition
          )
          session.update!(metadata: session.metadata.merge("deliver_to" => schedule.deliver_to)) if schedule.deliver_to
          turn = session.turns.order(:sequence).last
          row.update!(metadata: row.metadata.merge("session_id" => session.id, "turn_id" => turn.id))
        end
      end

      turn ||= redelivered_turn(claimed)
      TurnJob.perform_now(turn.id) if turn
    end

    private

    # This job_id already ran (or died mid-run): pick up ITS turn instead of opening a second
    # session. The claim CAS makes this a no-op when the first delivery actually finished.
    def redelivered_turn(claimed)
      return nil if claimed

      turn_id = Dedup.existing(DEDUP_SCOPE, job_id)&.metadata&.fetch("turn_id", nil)
      Turn.find_by(id: turn_id) if turn_id
    end
  end
end
