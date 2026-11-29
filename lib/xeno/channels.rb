# frozen_string_literal: true

module Xeno
  # The channel registry. A channel normalizes platform input into user messages, owns the session's
  # continuation token, and decides delivery of agent output. HTTP is built in; agent/channels/*.rb
  # declare the rest:
  #
  #   Xeno.channel :slack do
  #     signing_secret Rails.application.credentials.dig(:slack, :signing_secret)
  #     bot_token     Rails.application.credentials.dig(:slack, :bot_token)
  #   end
  #
  # Delivery is a failable nicety: the durable truth lives in the transcript and event rows, so a
  # failed post logs and moves on.
  module Channels
    INPUT_REQUEST_SCOPE = "input_request"

    module_function

    def registry
      @registry ||= {}
    end

    def register(name, channel)
      registry[name.to_sym] = channel
    end

    def build(name, &block)
      case name.to_sym
      when :slack
        Slack.new(&block)
      else
        raise Xeno::Error, "unknown channel type: #{name} (:slack is bundled; http is built in)"
      end
    end

    def for_session(session)
      registry[session.channel&.to_sym]
    end

    def deliver_completion(session, content)
      if (target = scheduled_target(session))
        channel_name, target_id = target.split(":", 2)
        registry[channel_name.to_sym]&.deliver_to(target_id, content)
      else
        for_session(session)&.deliver_completion(session, content)
      end
    rescue StandardError => e
      Rails.logger.warn("xeno: channel delivery failed for session #{session.id}: #{e.class}: #{e.message}")
    end

    # The "<channel>:<target>" a scheduled run's answer goes to, nil for any other session.
    def scheduled_target(session)
      session.metadata&.dig("deliver_to") if session.channel == "schedule"
    end

    def deliver_input_request(session, actions)
      for_session(session)&.deliver_input_request(session, actions)
    rescue StandardError => e
      Rails.logger.warn("xeno: channel input-request delivery failed for session #{session.id}: #{e.class}: #{e.message}")
    end

    # A park owes the session's channel one input-request delivery. The debt is a dedup row,
    # written in the park's own transaction and deleted once delivery has run, so a crash in
    # between leaves a debt the reaper pays (#redeliver_input_request). Sessions on channels
    # that deliver nothing owe nothing.
    def owe_input_request!(turn)
      return unless for_session(turn.session)

      Dedup.claim(INPUT_REQUEST_SCOPE, input_request_key(turn))
    end

    # Delivers the parked turn's request and settles the debt. A failed post logs and still
    # settles, as all delivery does; only a crash leaves the debt open.
    def deliver_owed_input_request(turn, actions)
      deliver_input_request(turn.session, actions) if actions.any?
      Dedup.where(scope: INPUT_REQUEST_SCOPE, key: input_request_key(turn)).delete_all
    end

    # Waiting turns whose current park still owes its input request, found in one query.
    def owing_turns
      turns = Turn.arel_table
      key = turns[:id].concat(Arel::Nodes.build_quoted(":")).concat(turns[:resumes])
      debt = Dedup.where(scope: INPUT_REQUEST_SCOPE).where(Dedup.arel_table[:key].eq(key))
      Turn.where(status: "waiting").where(debt.arel.exists)
    end

    # Pays an open debt for a turn still parked on it; true when there was one.
    def redeliver_input_request(turn)
      return false unless Dedup.existing(INPUT_REQUEST_SCOPE, input_request_key(turn))

      deliver_owed_input_request(turn, turn.actions.where(status: "pending_approval").order(:id).to_a)
      true
    end

    # One debt per park: resumes only moves while the turn is not waiting.
    def input_request_key(turn)
      "#{turn.id}:#{Turn.where(id: turn.id).pick(:resumes)}"
    end

    # A per-reply delta sink (post-then-edit streaming) when the session's channel opts in; nil
    # otherwise. Failable nicety like all delivery.
    def streamer_for(session)
      channel = for_session(session)
      return nil unless channel.respond_to?(:streamer_for)

      channel.streamer_for(session)
    rescue StandardError => e
      Rails.logger.warn("xeno: channel streamer setup failed for session #{session.id}: #{e.class}: #{e.message}")
      nil
    end
  end

  def self.channel(name, &block)
    channel = Channels.build(name, &block)
    Channels.register(name, channel)
    channel
  end
end
