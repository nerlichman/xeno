# frozen_string_literal: true

module Xeno
  # The HTTP channel: always mounted, fail-closed. The channel owns the continuation token (the
  # resume handle): create returns one, follow-up messages must present it, terminal states release
  # it, reset retires the session so the same token can start fresh.
  class SessionsController < ApiController # :nodoc:
    # POST /v1/sessions { message:, continuation_token: (optional) } Client-supplied tokens are
    # restricted to the reserved `http:` namespace — a crafted `slack:<channel>:<ts>` token would
    # otherwise hijack which Slack thread the agent posts into. Multipart requests may add files
    # under `files` (caps: config.max_attachment_bytes / attachment_content_types /
    # max_attachments_per_message); they are stored only once the request is otherwise valid.
    def create
      text = params.require(:message)
      token = params[:continuation_token].presence
      if token && !token.start_with?("http:")
        return render json: { error: "client-supplied continuation_token must use the http: namespace" },
                      status: :unprocessable_entity
      end
      token ||= "http:#{SecureRandom.base58(24)}"

      message = attach_files(text)
      session = Session.start!(
        message: message,
        channel: "http",
        principal: current_principal,
        continuation_token: token
      )

      render json: { session_id: session.id, continuation_token: session.continuation_token },
             status: :created
    rescue ActiveRecord::RecordNotUnique
      # The session never opened, so nothing references the uploads.
      Attachments.purge!(Attachments.blobs_of(message))
      render json: { error: "continuation_token already in use by an active session" },
             status: :conflict
    rescue Xeno::ProviderNotConfigured => e
      Attachments.purge!(Attachments.blobs_of(message))
      render json: { error: e.message }, status: :service_unavailable
    rescue Xeno::Error => e
      Attachments.purge!(Attachments.blobs_of(message))
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # POST /v1/sessions/:id/messages { message:, continuation_token:, steer: } The message joins
    # the active turn at its next model call; steer: false waits for the turn to end instead (see
    # Session#receive_message!). The response says which: joined, queued, or a new turn_id.
    def message
      session = find_owned_session!

      return render json: { error: "session is finished — start a new one" }, status: :gone unless session.active?

      supplied = params[:continuation_token].to_s
      unless supplied.present? && session.continuation_token.present? &&
             ActiveSupport::SecurityUtils.secure_compare(supplied, session.continuation_token)
        return render json: { error: "continuation_token missing or wrong" }, status: :forbidden
      end

      content = attach_files(params.require(:message))
      steer = ActiveModel::Type::Boolean.new.cast(params[:steer]) != false
      turn = session.receive_message!(content, principal: current_principal, steer: steer)
      joined = turn && !turn.previously_new_record?
      render json: { session_id: session.id, queued: turn.nil?, turn_id: turn&.id, joined: joined || nil }.compact,
             status: :accepted
    rescue Xeno::ProviderNotConfigured => e
      Attachments.purge!(Attachments.blobs_of(content))
      render json: { error: e.message }, status: :service_unavailable
    rescue Xeno::Error => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # POST /v1/sessions/:id/inputs { action_id:, decision: approve|deny, reason: } or { action_id:, answer: }
    # Besides the owner, a principal the action's approvers policy allows may answer it; anyone
    # else gets the ownership 404.
    def input
      session = Session.find(params[:id])
      actions = Action.joins(:turn).where(xeno_turns: { session_id: session.id })
      unless owns?(session)
        action = actions.find_by(id: params[:action_id])
        raise ActiveRecord::RecordNotFound unless action && Inputs.approver?(action, current_principal)
      end
      action ||= actions.find(params.require(:action_id))

      if action.kind == "question"
        Inputs.answer!(action, params.require(:answer), principal: current_principal)
      else
        case params.require(:decision)
        when "approve" then Inputs.approve!(action, principal: current_principal)
        when "deny" then Inputs.deny!(action, reason: params[:reason], principal: current_principal)
        else
          return render json: { error: "decision must be approve or deny" }, status: :unprocessable_entity
        end
      end

      render json: { action_id: action.id, status: action.reload.status,
                     turn_status: action.turn.reload.status }
    end

    # POST /v1/sessions/:id/cancel — stop the active turn, session intact. A parked/pending turn
    # cancels immediately (no process holds it); a running turn is cancelled cooperatively: the
    # runner reads the persisted flag before its next model call or tool call.
    def cancel
      session = find_owned_session!
      turn = session.turns.where(status: %w[pending running waiting]).order(:sequence).first

      return render json: { error: "no active turn" }, status: :conflict unless turn

      if turn.status == "running"
        session.chat.cancel
        render json: { turn_id: turn.id, cancelling: true }, status: :accepted
      else
        # Settle BEFORE cancelling: a parked turn's assistant tool_calls are still unanswered, and
        # leaving them dangling bricks the session (every later generate replays the malformed
        # transcript).
        session.settle_unanswered_tool_calls!(turn, reason: "cancelled by user")
        turn.update!(status: "cancelled")
        session.update!(status: "running") if session.status == "waiting"
        session.emit_turn_settled(turn, "cancelled")
        render json: { turn_id: turn.id, cancelled: true }
      end
    end

    # POST /v1/sessions/:id/compact — manual compaction. Runs as a claimed turn: queues behind
    # active or parked work, never appends a user message.
    def compact
      session = find_owned_session!

      return render json: { error: "session is finished" }, status: :gone unless session.active?
      if session.turns.where(kind: "compaction", status: %w[pending running]).exists?
        return render json: { error: "a compaction is already queued" }, status: :conflict
      end

      turn = session.stage_compaction_turn!(reason: "manual")
      turn.enqueue!
      render json: { session_id: session.id, turn_id: turn.id, status: "requested" }, status: :accepted
    end

    # GET /v1/sessions/:id/usage — tokens and cost from the per-attempt usage ledger (the numbers
    # the budgets enforce: every attempt counts, and compaction never shrinks them).
    def usage
      session = find_owned_session!
      render json: { session_id: session.id, status: session.status }.merge(session.usage_summary)
    end

    # POST /v1/sessions/:id/reset — retire the session (the /new command); releases the continuation
    # token so the same handle can start fresh.
    def reset
      session = find_owned_session!

      return render json: { error: "session already finished" }, status: :gone unless session.active?

      session.chat.cancel if session.turns.where(status: "running").exists?
      released = session.continuation_token
      session.finish!("completed")

      render json: { session_id: session.id, released_continuation_token: released }
    end

    private

    # The message payload with any multipart `files` stored as attachments. Cap violations raise
    # Xeno::Error before anything reaches the session.
    def attach_files(message)
      Attachments.payload(message, Attachments.store_uploads!(params[:files]))
    end
  end
end
