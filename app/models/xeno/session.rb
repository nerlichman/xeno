# frozen_string_literal: true

module Xeno
  # = Sessions
  #
  # A session is one durable conversation with the agent. It can live for days or weeks and
  # survive deploys, crashes, and restarts, because everything it is lives in rows: the transcript
  # chat, the turn ledger, and the append-only event stream.
  #
  # A session is identified two ways. The id is the stable handle for inspection and streaming.
  # The continuation_token is the resume handle a channel owns — this Slack thread, this HTTP
  # client — unique among active sessions and released when the session ends, so the same token
  # can start fresh.
  class Session < ApplicationRecord
    enum :status, %w[running waiting completed failed].index_with(&:itself), validate: true

    belongs_to :chat, class_name: "Xeno::Chat"
    has_many :turns, class_name: "Xeno::Turn", dependent: :destroy
    has_many :events, class_name: "Xeno::Event", dependent: :destroy
    has_many :pending_messages, class_name: "Xeno::PendingMessage", dependent: :destroy
    after_destroy { Memory.where(scope_key: "session:#{id}").delete_all }

    # Opens a session for a first user message: builds the transcript chat per the resolved agent
    # definition, stamps channel + principal, and stages turn 1. The caller enqueues the returned
    # turn's job after the transaction commits (Session.start! does both).
    def self.open!(message:, channel: nil, principal: nil, continuation_token: nil, definition: Xeno.definition)
      transaction do
        chat = Chat.new
        options = definition.config.model_options
        chat.apply_runtime_options!(options)
        chat.provider = options[:provider].to_s if options[:provider]
        chat.model = definition.config.resolved_model
        chat.save!

        session = create!(
          agent: definition.name,
          chat: chat,
          channel: channel,
          principal: principal,
          continuation_token: continuation_token
        )
        session.emit("session.started", { agent: definition.name, channel: channel })
        session.stage_turn!(message, principal: principal, definition: definition)
        session
      end
    end

    # Convenience for callers without transactional needs: open + enqueue.
    def self.start!(message:, **options)
      session = open!(message: message, **options)
      session.turns.last.enqueue!
      session
    end

    # Stages the next turn for one or more messages: persists each user message, refreshes
    # instructions, and appends the turn row, which runs as +principal+, the messages' sender.
    # Runs in the caller's process so TurnJob replays never double-add the user message.
    #
    # defer_transcript: the turn row carries the messages and the runner writes them at claim time.
    # Required whenever an earlier turn may still be mid-flight — appending user rows behind
    # unanswered tool calls would wedge every later generate.
    #
    # Raises Xeno::ProviderNotConfigured, and stages nothing, when the model's provider is missing
    # a setting such as its API key.
    def stage_turn!(messages, principal: self.principal, definition: Xeno.definition, emit_received: true,
                    defer_transcript: false)
      # Not Array(): a single attachment-carrying message is a Hash, which Array() would split
      # into pairs.
      contents = messages.is_a?(Array) ? messages : [ messages ]
      transaction do
        unless defer_transcript
          # with_instructions triggers the first to_llm build, so a fresh chat record must get its
          # runtime options back first. nil clears: an agent whose instructions were removed sheds
          # the stale system row.
          chat.apply_runtime_options!(definition.config.model_options)
          chat.with_instructions(definition.instructions_for(session: self, principal: principal))
          contents.each { |content| Attachments.append_user_message!(chat, content) }
        end
        turn = Turn.append!(self, user_message: { contents: contents }, principal: principal,
                                  transcript_deferred: defer_transcript)
        if emit_received
          contents.each { |content| emit("message.received", received_event_data(content, turn)) }
        end
        emit("turn.started", { turn_id: turn.id, sequence: turn.sequence })
        turn
      end
    rescue RubyLLM::ConfigurationError => e
      raise ProviderSetup.error(definition, e)
    end

    # The channel entry point for follow-up messages. +principal+ is who sent it (default: the
    # session's own). Where the message goes depends on the session's active turn:
    #
    # - none: it starts a turn, staged and enqueued at once.
    # - running or not yet started, and +principal+ is the turn's requester: it joins the turn,
    #   reaching the model at the next model call. <tt>steer: false</tt> makes it wait instead.
    # - parked: a message that answers the oldest open input answers it: for an approval, an
    #   option by id, label or number (approve or 1, deny or 2) from someone who may answer it
    #   (see Xeno::Inputs); any text for a free-form question; a choice by number or label.
    #   Otherwise one from the requester withdraws every unanswered approval and question (the
    #   calls end denied, without running) and joins the turn, which resumes; the turn cannot end
    #   until its requester acts, so +steer+ makes no difference here.
    # - otherwise it waits for the turn to end and becomes a turn of its own, under its sender. On
    #   a parked session it is staged at once, as a visible turn.
    #
    # Returns the turn the message went to, or nil when it waits.
    def receive_message!(content, principal: self.principal, steer: true, definition: Xeno.definition)
      staged = nil
      turn = transaction do
        reload(lock: true) # the session row first, as parking, resolving and reset take it
        active = turns.active.order(:sequence).first

        if active.nil?
          staged = stage_turn!(content, principal: principal, definition: definition)
        elsif active.waiting? && answer_open_input!(active, content, principal, definition)
          active
        elsif active.waiting? && active.requested_by?(principal)
          withdraw_open_inputs!(active)
          join_turn!(active, content, principal)
        elsif steer && active.joinable_by?(principal)
          join_turn!(active, content, principal)
        else
          pending_messages.create!(payload: { "content" => content }, principal: principal)
          emit("message.received", received_event_data(content).merge(queued: true))
          nil
        end
      end

      staged&.enqueue!
      drain_pending_messages!(definition: definition) if turn.nil? && reload.waiting?
      turn
    end

    # Same as receive_message! with steering, kept for callers that ask for it by name.
    def steer!(content, principal: self.principal, definition: Xeno.definition)
      receive_message!(content, principal: principal, steer: true, definition: definition)
    end

    # Ends every unanswered approval and question of a parked +turn+ without running it: a new
    # message from the requester takes their place. Answers already given stand.
    def withdraw_open_inputs!(turn) # :nodoc:
      turn.actions.where(status: "pending_approval").order(:id).lock.each do |action|
        result = action.kind_question? ? WITHDRAWN_QUESTION : WITHDRAWN_APPROVAL
        action.update!(status: "denied", output: { "content" => result, "withdrawn" => true })
        Inputs.mirror_decision(action, "denied")
        emit("interaction.settled", action.interaction_event_data.merge(outcome: "withdrawn", responder: nil))
      end
    end

    WITHDRAWN_APPROVAL = JSON.generate({
      denied: true, withdrawn: true,
      reason: "A new message from the user withdrew this request before anyone answered it; the call did not run."
    })
    WITHDRAWN_QUESTION = JSON.generate({
      withdrawn: true, reason: "A new message from the user arrived instead of an answer."
    })
    private_constant :WITHDRAWN_APPROVAL, :WITHDRAWN_QUESTION

    # Folds the queued messages into next turns, one per run of messages from the same sender,
    # each running as that sender. Messages that joined a turn which then ended without taking
    # them (failed or cancelled) fold the same way. Called when a turn parks or ends and on
    # messages to a parked session. Returns the first staged turn. Always defers the transcript:
    # a drained turn may sit behind unanswered tool calls, so its user rows are written only at
    # claim — turn order and transcript order can never diverge. Row locks make a racing drain
    # fold each message exactly once.
    def drain_pending_messages!(definition: Xeno.definition)
      staged = []
      transaction do
        queued = pending_messages.order(:id).lock.to_a.reject { |message| message.turn&.active? }
        queued.chunk_while { |a, b| Inputs.same_principal?(a.principal, b.principal) }.each do |run|
          staged << stage_turn!(run.map { |m| m.payload["content"] }, principal: run.first.principal,
                                definition: definition, emit_received: false, defer_transcript: true)
          run.each(&:destroy!)
        end
      end
      staged.first
    end

    # Stages a compaction turn (summarize-and-replace, executed by the runner under a normal claim).
    # It queues behind any active or parked turn via the ordinary session-ordering machinery and
    # never appends a synthetic user message.
    def stage_compaction_turn!(reason:, used: nil, limit: nil)
      transaction do
        request = { "reason" => reason, "used" => used, "limit" => limit }.compact
        turn = Turn.append!(self, kind: "compaction", user_message: { "compaction" => request }, principal: principal)
        emit("context.started", { "turn_id" => turn.id }.merge(request))
        emit("turn.started", { turn_id: turn.id, sequence: turn.sequence })
        turn
      end
    end

    # Tokens and cost for this session, summed from the per-attempt usage ledger — the same rows
    # the budgets read, so retries and failed attempts count here too. Costs are the provider's
    # own numbers; nil when the model has no pricing in the registry. +after+ (a ledger row id)
    # sums only the rows written since.
    def usage_summary(after: nil)
      # reorder(nil): the association carries a default order, which Postgres rejects around
      # aggregates.
      rows = chat.ruby_llm_usages.reorder(nil)
      rows = rows.where(id: (after + 1)..) if after
      sums = rows.pick(
        Arel.sql("SUM(input_tokens), SUM(output_tokens), SUM(cache_read_tokens), " \
                 "SUM(cache_write_tokens), SUM(thinking_tokens), SUM(total_cost), COUNT(*)")
      ) || []
      {
        input_tokens: sums[0].to_i,
        output_tokens: sums[1].to_i,
        cache_read_tokens: sums[2].to_i,
        cache_write_tokens: sums[3].to_i,
        thinking_tokens: sums[4].to_i,
        total_cost: sums[5]&.to_f,
        entries: sums[6].to_i
      }
    end

    def emit(event_type, data = {})
      Event.append!(self, event_type, data)
    end

    # Ends +turn+ in the stream: turn.settled with its +outcome+ (completed, failed or cancelled).
    # A compaction turn that ends without compacting ends its context item the same way; one that
    # compacted already emitted context.settled with the rewrite.
    def emit_turn_settled(turn, outcome, error: nil)
      data = { turn_id: turn.id, sequence: turn.sequence, outcome: outcome }
      data[:error] = error if error
      emit("context.settled", data.except(:sequence)) if turn.kind_compaction? && outcome != "completed"
      emit("turn.settled", data)
    end

    # message.received data: text plus an attachment count when the message carries files — never
    # the payload hash, so consumers keep reading a plain string.
    def received_event_data(content, turn = nil)
      data = { content: Attachments.text_of(content) }
      attachment_count = Attachments.blob_ids_of(content).size
      data[:attachments] = attachment_count if attachment_count.positive?
      data[:turn_id] = turn.id if turn
      data
    end

    # Called before a turn dies with tool calls still unanswered: every dangling call gets a tool
    # result in the transcript. Without this the unanswered rows make every later generate a
    # provider 400 and the session is bricked. A completed action injects its recorded output, a
    # call that started without recording one settles as interrupted, and everything else gets a
    # denial, recorded on the action row. It works on the transcript rows, without building the
    # model's chat, so it settles even when the provider is missing its key.
    def settle_unanswered_tool_calls!(turn, reason:)
      chat_record = Chat.find(chat_id)
      last_assistant = chat_record.messages_association.where(role: "assistant").last
      return unless last_assistant

      last_assistant.ruby_llm_tool_calls.where(result_id: nil).order(:id).each do |tool_call|
        call = tool_call.to_llm
        action = turn.actions.find_by(tool_call_id: call.id)
        open = action&.pending_approval?
        if action&.completed?
          content = action.output&.fetch("content", nil).to_s
          status = "completed"
        elsif action&.running? || action&.interrupted?
          content = Action::INTERRUPTED_RESULT
          status = "interrupted"
        else
          content = JSON.generate({ denied: true, reason: reason })
          status = "denied"
        end

        transaction do
          action.update!(status: status, output: { "content" => content }) if action && status != "completed"
          tool_call.update!(result: chat_record.messages_association.create!(role: "tool", content: content))
        end
        emit("interaction.settled", action.interaction_event_data.merge(outcome: "cancelled", responder: nil)) if open
        emit("call.settled", Action.settled_event_data(turn, call, action, status))
      end
    end

    # Only the earliest active turn can hold unanswered calls (turns run in order), so it is the
    # one to settle, and only when no runner owns it.
    def cancel_open_turns!
      open = turns.active.order(:sequence).to_a
      return if open.empty?

      settle_unanswered_tool_calls!(open.first, reason: "session closed") unless open.first.running?
      open.reject(&:running?).each do |turn|
        # Conditional, so a turn a worker claimed meanwhile stays its runner's.
        cancelled = Turn.where(id: turn.id, status: %w[pending waiting])
                        .update_all(status: "cancelled", updated_at: Time.current)
        emit_turn_settled(turn, "cancelled") if cancelled == 1
      end
    end
    private :cancel_open_turns!

    # Answers the oldest open input of a parked turn with this message when the message answers
    # it: an option by id, label or number for an approval, any text for a free-form question, a
    # matching choice otherwise. Returns the answered action, or nil. A message carrying files
    # answers nothing, and an approval answer from someone who may not answer is an ordinary
    # message.
    def answer_open_input!(turn, content, principal, definition)
      oldest = turn.actions.where(status: "pending_approval").order(:id).first
      return unless oldest && Attachments.blob_ids_of(content).empty?

      text = Attachments.text_of(content)
      if oldest.kind_question?
        answer = Inputs.match_answer(oldest, text)
        Inputs.answer!(oldest, answer, principal: principal) if answer
      else
        case Inputs.match_decision(text)
        when "approved" then Inputs.approve!(oldest, principal: principal, definition: definition)
        when "denied" then Inputs.deny!(oldest, principal: principal, definition: definition)
        end
      end
    rescue Xeno::ResponderRefused
      nil
    end
    private :answer_open_input!

    # The message waits as a queue row bound to +turn+, which takes it at its next model call;
    # a parked turn resumes for it.
    def join_turn!(turn, content, principal)
      pending_messages.create!(payload: { "content" => content }, principal: principal, turn: turn)
      emit("message.received", received_event_data(content, turn).merge(joined: true))
      Inputs.resume_turn(turn) if turn.waiting?
      turn
    end
    private :join_turn!

    # The session-scoped KV store (see Xeno::SessionState).
    def state
      @state_handle ||= SessionState.new(self)
    end

    def active?
      running? || waiting?
    end

    # Terminal states release the continuation token (a finished session must not squat a channel
    # thread's token); a copy stays in metadata for audit. Nothing stays answerable or runnable:
    # a parked turn's unanswered calls settle as denied, the way cancel settles them, and waiting
    # and queued turns cancel. A running turn is its runner's to stop.
    def finish!(new_status)
      raise ArgumentError, "not a terminal status: #{new_status}" unless %w[completed failed].include?(new_status)

      transaction do
        audit = (metadata || {}).merge("released_continuation_token" => continuation_token)
        # State is working memory for the conversation; reset clears it.
        update!(status: new_status, continuation_token: nil, metadata: audit, state: {})
        cancel_open_turns!
        emit("session.ended", { outcome: new_status })
      end
    end
  end
end
