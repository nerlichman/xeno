# frozen_string_literal: true

module Xeno
  # The Slack endpoint — one URL for the Events API and interactivity (point both Request URLs
  # here). The generic auth lambda is skipped — Slack's own request signature IS the
  # authentication (verified in constant time), and it fails closed: no configured slack
  # channel = 404, bad or stale signature = 401.
  class SlackController < ApiController # :nodoc:
    skip_before_action :authenticate!

    def events
      # Loading the agent registers its channels; the first request a process serves may be this one.
      Xeno.definition
      channel = Channels.registry[:slack]
      return head :not_found unless channel

      raw = request.raw_post
      unless channel.verify_signature(
        request.headers["X-Slack-Request-Timestamp"],
        request.headers["X-Slack-Signature"],
        raw
      )
        return head :unauthorized
      end

      # Interactivity (button clicks) arrives form-encoded with the JSON in a `payload` field;
      # events arrive as a JSON body. Both ack fast and process on the queue.
      payload =
        if request.media_type == "application/x-www-form-urlencoded"
          JSON.parse(params.require(:payload))
        else
          JSON.parse(raw)
        end
      return render json: { challenge: payload["challenge"] } if payload["type"] == "url_verification"

      enqueue_event(payload)
      head :ok
    end

    private

    # Fast ack (Slack retries anything past its 3s window) with retry dedup: the event_id claim and
    # the job enqueue commit together, so a retry storm yields one processing job, and a crash
    # before the ack leaves the claim for the retry to win. Events without an event_id process
    # without dedup rather than being dropped.
    def enqueue_event(payload)
      event_id = payload["event_id"]
      if event_id.present?
        Dedup.transaction do
          SlackEventJob.perform_later(payload) if Dedup.claim("slack_event", event_id)
        end
      else
        SlackEventJob.perform_later(payload)
      end
    end
  end
end
