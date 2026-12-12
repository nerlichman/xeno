# frozen_string_literal: true

module Xeno
  # Drives one turn to completion or to a park, checkpointing every move in the database. Uses
  # RubyLLM's decomposed loop (`generate`, self-executed tools, `add_message` injection) and never
  # `complete` (a turn must bound its model calls) or `run_tools`: the runner records who decided
  # each approval and when, marks each call started before its body runs, and writes the action
  # row in the same transaction as the result.
  #
  # Invariants:
  # - A tool call is marked started, fenced on the claim token, before its body runs, and its
  #   result commits with the transcript injection in one transaction. A started call never runs
  #   again: on replay it reads as interrupted, outcome unknown.
  # - Every write is fenced on the claim token; a zombie affects zero rows.
  # - Trailing blank assistant rows (mid-generate crash artifacts) are
  #   removed before anything else.
  class TurnRunner # :nodoc:
    include Compaction

    attr_reader :turn, :session, :definition, :token

    def initialize(turn, definition: Xeno.definition)
      @turn = turn
      @session = turn.session
      @definition = definition
    end

    def run
      @token = turn.claim!
      return :not_claimed unless token

      ActiveSupport::Notifications.instrument("xeno.turn", turn_id: turn.id, session_id: session.id) do
        run_claimed
      end
    rescue Xeno::Fenced
      :fenced
    end

    private

    def run_claimed
      # A pristine record instance: a memoized to_llm built elsewhere (e.g. by stage_turn! in this
      # same process) would ignore the runtime attrs prepare_chat sets (protocol,
      # assume_model_exists).
      @chat = Chat.find(session.chat_id)
      clear_stale_cancellation

      if turn.kind == "compaction"
        run_compaction
        return :completed
      end

      prepare_chat
      remove_crash_artifacts
      stage_deferred_transcript!

      begin
        run_steps
      rescue Xeno::Parked => parked
        # Schedules have no human to wait for: a gated tool (or ask_question) in a schedule run
        # deterministically fails the turn.
        if session.channel == "schedule"
          fail_schedule_park
          return :failed
        end

        outcome = park_turn(parked.actions)
        retry if outcome == :withdrawn # a message joined meanwhile: its turn goes on
        return outcome
      end
      :completed
    rescue Xeno::Interrupted
      interrupt_turn
      :interrupted
    rescue RubyLLM::CancelledError
      cancel_turn
    rescue Xeno::BudgetExceeded => e
      session.emit("budget.exceeded", {
        turn_id: turn.id, axis: e.axis, used: e.used, limit: e.limit
      })
      fail_turn(e)
      :failed
    rescue Xeno::MaxStepsExceeded, Xeno::NoProgress => e
      fail_turn(e)
      :failed
    rescue RubyLLM::ConfigurationError => e
      # A missing provider key in this worker: retries would only climb the poison ladder.
      session.settle_unanswered_tool_calls!(turn, reason: "turn failed: the model's provider is not configured")
      fail_turn(ProviderSetup.error(definition, e))
      :failed
    rescue Xeno::Fenced
      raise
    rescue StandardError => e
      release_for_retry(e)
      raise
    end

    # assume_model_exists and protocol are not persisted on the chat record — every process
    # re-applies them from the definition before the first to_llm build (which with_tools triggers).
    # A host's config.context_budget is cleared: requests carry the transcript as stored, held to
    # size by max_tool_result_bytes and compaction.
    def prepare_chat
      @chat.apply_runtime_options!(definition.config.model_options)
      @chat.with_tools(Xeno::AskQuestion, *definition.tool_classes, *framework_tools.values)
      @chat.with_context_budget(nil)
    end

    # The built-in tools an agent gets by declaring something: connection_search and
    # connection_call with connections, load_skill with skills, and the tools of each memory slot
    # this turn can reach.
    def declared_framework_tools
      tools = []
      tools.concat(Connections.framework_tools) if definition.respond_to?(:connections) && definition.connections.any?
      tools << Skills::LoadSkill if definition.respond_to?(:skills) && definition.skills.any?
      tools.concat(reachable_memories.flat_map { |slot| slot.tools.values })
      tools
    end

    # The memory slots whose records this turn may read and write: a principal slot needs the
    # turn to have a principal.
    def reachable_memories
      return [] unless definition.respond_to?(:memories)

      definition.memories.values.select { |slot| slot.available?(session, turn.principal) }
    end

    # Runs the model call with the memory records in front of it as a user message that exists
    # only for the call, placed before the latest user message. It is never a transcript row, so
    # compaction cannot summarize it and history never repeats it, and everything before it, the
    # system prompt and the earlier history, is the same bytes whatever the records say. Built
    # again for every call, since the model may have written records since.
    def with_memory_recall
      text = MemorySlot.recall(reachable_memories.index_by(&:name), session: session, principal: turn.principal)
      return yield unless text

      messages = @chat.to_llm.messages
      recall = RubyLLM::Message.new(role: :user, content: text)
      messages.insert(messages.rindex { |message| message.role == :user } || messages.size, recall)
      begin
        yield
      ensure
        messages.delete_if { |message| message.equal?(recall) }
      end
    end

    # A cancellation flag set before this turn claimed targeted work that no longer exists; clear
    # it. Cancellation is cooperative, so a cancel landing between the claim and this clear is an
    # accepted loss.
    def clear_stale_cancellation
      Chat.where(id: @chat.id, cancelled: true).update_all(cancelled: false)
    end

    # A kill mid-generate leaves a blank assistant row. Trailing blank assistant rows are crash
    # artifacts; delete them.
    def remove_crash_artifacts
      loop do
        last = @chat.messages_association.order(:id).last
        break unless last&.role == "assistant" && last.content.blank? && !last.tool_call?

        last.destroy!
        @chat.messages_association.reset
      end
      sync_llm_messages
    end

    def sync_llm_messages
      @chat.reload
    end

    # A drained turn carries its user messages in the turn row until it is claimed; appending
    # earlier would corrupt a mid-flight transcript. The appends and the flag flip commit together
    # and the flip is fenced, so a crash replays and a zombie stages nothing. Instructions refresh
    # here too.
    def stage_deferred_transcript!
      return unless turn.transcript_deferred?

      contents = Array(turn.user_message&.fetch("contents", nil))
      ActiveRecord::Base.transaction do
        @chat.with_instructions(definition.instructions_for(session: session, principal: turn.principal))
        contents.each { |content| Attachments.append_user_message!(@chat, content) }
        turn.fenced_update!(token, transcript_deferred: false)
      end
      sync_llm_messages
    end

    # Steps until the turn completes. Messages that joined the turn go in at the model boundary,
    # once every call of the last step has its result.
    def run_steps
      previously_unanswered = nil
      loop do
        checkpoint_shutdown!

        calls = unanswered_tool_calls
        if calls.any?
          detect_no_progress!(previously_unanswered, calls)
          previously_unanswered = calls.map(&:id)
          resolve_tool_calls(calls)
        elsif join_steering_messages!
          next
        elsif @chat.complete?
          break if complete_turn
        else
          previously_unanswered = nil
          checkpoint_cancel!
          generate_step
        end
      end
    end

    # Appends the messages that joined this turn, in one fenced commit with the removal of their
    # queue rows, and returns whether there were any. An answer the model already gave is
    # delivered first, since the turn goes on.
    def join_steering_messages!
      joined = session.pending_messages.where(turn_id: turn.id).order(:id).to_a
      return false if joined.empty?

      deliver_final_answer if @chat.complete?
      @stream_delivered = false
      ActiveRecord::Base.transaction do
        turn.heartbeat!(token)
        joined.each { |message| Attachments.append_user_message!(@chat, message.payload["content"]) }
        PendingMessage.where(id: joined.map(&:id)).delete_all
      end
      sync_llm_messages
      true
    end

    # A resolve iteration answers every call in its batch or raises (Parked, at minimum). Reading
    # the same unanswered set twice in a row means the answers are not sticking — a foreign
    # execution path left a call the transcript cannot answer (observed live in the park-seam
    # spike) — and every further iteration would repeat it. Fail the turn instead.
    def detect_no_progress!(previously_unanswered, calls)
      ids = calls.map(&:id)
      return unless ids == previously_unanswered

      raise Xeno::NoProgress,
            "resolve loop made no progress: tool call(s) #{ids.join(', ')} still unanswered after a full iteration"
    end

    # Unanswered tool calls from the last assistant message, in request order.
    def unanswered_tool_calls
      llm = @chat.to_llm
      last_assistant = llm.messages.reverse.find { |m| m.role == :assistant }
      return [] unless last_assistant&.tool_call?

      answered = llm.messages.select { |m| m.role == :tool }.map(&:tool_call_id).compact.to_set
      last_assistant.tool_calls.values.reject { |call| answered.include?(call.id) }
    end

    # Resolves the batch: replays recorded work, injects denials, executes what may run, and
    # collects what needs a human. Ungated calls in a mixed batch execute before the park; the
    # resume replays their recorded results.
    def resolve_tool_calls(calls)
      blocking = []

      calls.each do |call|
        kind = call.name == "ask_question" ? "question" : "tool"
        action = record_action(call, kind)

        next if replay_completed_action(action, call)
        next if replay_denied_action(action, call)
        next if replay_failed_action(action, call)
        next if replay_started_action(action, call)

        checkpoint_cancel!
        case action.status
        when "pending_approval"
          blocking << action # parked before; still unresolved
        when "approved"
          execute_action(action, call)
        else # pending
          if kind == "question"
            blocking << request_input(action, call)
          else
            case approval_decision(action, call)
            when :park then blocking << request_input(action, call)
            when :deny then deny_action(action, call)
            else execute_action(action, call)
            end
          end
        end
      end

      raise Xeno::Parked.new(actions: blocking) if blocking.any?
    end

    # Connection calls are recorded under the remote tool's qualified name with the
    # model-authored arguments — the approval record and the events say what actually runs.
    def record_action(call, kind)
      requested = requested_call(call)
      Action.record!(turn, call, kind: kind, tool_name: requested[:tool], input: requested[:arguments])
    end

    # What +call+ runs, as its action row records it.
    def requested_call(call)
      if connection_call?(call) && (qualified = wrapped_tool_name(call))
        { tool: qualified, arguments: wrapped_arguments(call) }
      else
        { tool: call.name, arguments: call.arguments }
      end
    end

    def connection_call?(call)
      call.name == Connections::ConnectionCall.tool_name &&
        definition.respond_to?(:connections) && definition.connections.any?
    end

    def wrapped_tool_name(call)
      arguments = call.arguments
      arguments.is_a?(Hash) ? (arguments["tool"] || arguments[:tool]).presence : nil
    end

    def wrapped_arguments(call)
      arguments = call.arguments
      inner = arguments.is_a?(Hash) ? (arguments["arguments"] || arguments[:arguments]) : nil
      inner.is_a?(Hash) ? inner : {}
    end

    # Where a pending gated call goes: :run (execute now), :park (wait for a human), or :deny
    # (settle with a denial, no human). A connection call is gated by its connection's policy
    # under the qualified name; an authored tool by its own.
    def approval_decision(action, call)
      if connection_call?(call)
        connection, = Connections.resolve(definition, action.tool_name)
        return :run unless connection # execution answers with an unknown-tool error

        decide(connection.approval, action)
      else
        tool_class = definition.tools[call.name] || framework_tools[call.name]
        return :run unless tool_class.respond_to?(:approval)

        # A tool declaring RubyLLM's requires_approval without a xeno policy gets the gate. An
        # explicit xeno policy, even :never, wins.
        if tool_class.respond_to?(:approval_declared?) && !tool_class.approval_declared? &&
           tool_class.respond_to?(:requires_approval?) && tool_class.requires_approval?
          return :park
        end

        decide(tool_class.approval, action)
      end
    end

    # A lambda may answer :approve/:deny to decide without a human; any other truthy return
    # parks, falsy runs.
    def decide(policy, action)
      case policy
      when :never, nil then :run
      when :always then :park
      when :once then remembered_approval?(action.tool_name) ? :run : :park
      when Proc
        case result = policy.call(approval_context(action))
        when :approve then :run
        when :deny then :deny
        else result ? :park : :run
        end
      else
        raise Xeno::Error, "unknown approval policy #{policy.inspect}"
      end
    end

    # :once follows the latest human answer to this tool's prompts in the session, whatever the
    # arguments. The answers to one park count as one answer, and a denial among them wins.
    def remembered_approval?(tool_name)
      answers = Action.joins(:turn)
                      .where(xeno_turns: { session_id: session.id }, tool_name: tool_name, kind: "tool")
                      .where(status: %w[approved running completed failed interrupted denied])
                      .where.not(resolved_at: nil)
                      .reject { |answer| answer.resolved_by == { "policy" => "auto" } }
      latest = answers.max_by { |answer| [ answer.resolved_at, answer.id ] }
      return false unless latest

      answers.select { |answer| same_park?(answer, latest) }.none?(&:denied?)
    end

    # A turn parks on one batch at a time and resumes only once every prompt in it is answered, so
    # two answers belong to the same park exactly when their prompts were open together.
    def same_park?(answer, other)
      answer.turn_id == other.turn_id &&
        answer.created_at <= other.resolved_at && other.created_at <= answer.resolved_at
    end

    # Connection calls carry the qualified name and the model-authored arguments — the same
    # values the action row records. The principal is the turn's.
    def approval_context(action)
      ApprovalContext.new(
        session: session, turn: turn,
        tool_name: action.tool_name, arguments: action.input,
        principal: turn.principal
      )
    end

    def request_input(action, call)
      action.update!(status: "pending_approval")
      session.emit("interaction.opened", action.interaction_event_data.merge(arguments: action.input))
      action
    end

    # A policy that answers :deny settles the call in place: denial recorded, result injected,
    # no human in the loop. The model reads it like any user denial.
    def deny_action(action, call)
      content = JSON.generate({ denied: true, reason: "denied by approval policy" })
      turn.heartbeat!(token)
      ActiveRecord::Base.transaction do
        action.update!(status: "denied", output: { "content" => content },
                       resolved_at: Time.current, resolved_by: { "policy" => "auto" })
        Inputs.mirror_decision(action, "denied")
        inject_result(call, content)
      end
      session.emit("call.settled", Action.settled_event_data(turn, call, action, "denied"))
    end

    def replay_denied_action(action, call)
      return false unless action.status == "denied"

      unless answered?(call)
        content = action.output&.fetch("content", nil) || JSON.generate({ denied: true })
        inject_result(call, content)
        session.emit("call.settled", Action.settled_event_data(turn, call, action, "denied"))
      end
      true
    end

    def answered?(call)
      @chat.to_llm.messages.any? { |m| m.role == :tool && m.tool_call_id == call.id }
    end

    # A completed action whose result is not yet in the transcript — an answered question, or a
    # self-heal after replay. Inject the recorded output; never re-execute.
    def replay_completed_action(action, call)
      return false unless action.completed?

      unless answered?(call)
        inject_result(call, action.output&.fetch("content", nil).to_s)
        session.emit("call.settled", Action.settled_event_data(turn, call, action, "completed"))
      end
      true
    end

    # A raising tool must not reach the queue's retry ladder — without the action-row checkpoint
    # every retry would re-execute it. The exception becomes an error tool result the model can
    # recover from, and the failed action replays like any other checkpoint; a call whose outcome
    # is unknown (Xeno::OutcomeUnknown) ends interrupted instead. Whatever the result, it is held
    # to config.max_tool_result_bytes before it is stored (see Xeno::ToolResult).
    def execute_action(action, call)
      tool_class = definition.tools[call.name] || framework_tools[call.name]
      failure = nil
      content =
        if tool_class
          arguments, argument_errors = Arguments.coerce(tool_class, call.arguments)
          if argument_errors.any?
            failure = Xeno::Error.new("invalid arguments: #{argument_errors.join('; ')}")
            JSON.generate({ error: "invalid arguments for #{call.name}", details: argument_errors })
          else
            mark_started(action)
            begin
              result = ActiveSupport::Notifications.instrument("xeno.action", turn_id: turn.id, tool: action.tool_name) do
                tool = tool_class.new
                tool.session = session
                tool.principal = turn.principal
                tool.definition = definition if tool.respond_to?(:definition=)
                with_heartbeat { tool.call(tool_call: call, **arguments) }
              end
              stringify_result(result)
            rescue Xeno::OutcomeUnknown => e
              failure = e
              Action::INTERRUPTED_RESULT
            rescue StandardError => e
              failure = e
              JSON.generate({ error: "#{call.name} raised #{e.class.name}: #{e.message}" })
            end
          end
        else
          JSON.generate({ error: "unknown tool: #{call.name}" })
        end
      content = ToolResult.clamp(content)
      status =
        case failure
        when nil then "completed"
        when Xeno::OutcomeUnknown then "interrupted"
        else "failed"
        end

      turn.heartbeat!(token)
      ActiveRecord::Base.transaction do
        action.update!(status: status, output: { "content" => content })
        inject_result(call, content)
      end
      settled = Action.settled_event_data(turn, call, action, status)
      settled[:error] = failure.message if failure
      session.emit("call.settled", settled)
    end

    def framework_tools
      @framework_tools ||= declared_framework_tools.index_by(&:tool_name)
    end

    # A failed action is a checkpoint too: the recorded error result is injected on replay — the
    # tool is never re-executed.
    def replay_failed_action(action, call)
      return false unless action.status == "failed"

      unless answered?(call)
        inject_result(call, action.output&.fetch("content", nil).to_s)
        session.emit("call.settled", Action.settled_event_data(turn, call, action, "failed"))
      end
      true
    end

    # The start mark commits before the body runs and only while this runner holds the claim, so a
    # zombie never starts a call and a crash never runs one twice.
    def mark_started(action)
      ActiveRecord::Base.transaction do
        turn.heartbeat!(token)
        action.update!(status: "running")
      end
      session.emit("call.started", { turn_id: turn.id, call_id: action.tool_call_id, tool: action.tool_name })
    end

    # A call that started and recorded no result may have run, fully or in part: it never runs
    # again. The model reads that its outcome is unknown.
    def replay_started_action(action, call)
      return false unless action.running? || action.interrupted?

      unless answered?(call)
        turn.heartbeat!(token)
        ActiveRecord::Base.transaction do
          action.update!(status: "interrupted", output: { "content" => Action::INTERRUPTED_RESULT }) if action.running?
          inject_result(call, action.output&.fetch("content", nil).to_s)
        end
        session.emit("call.settled", Action.settled_event_data(turn, call, action, "interrupted"))
      end
      true
    end

    def inject_result(call, content)
      @chat.add_message(role: :tool, content: content, tool_call_id: call.id)
    end

    # Keeps the claim alive through model calls and tool bodies, the calls that can outlast
    # turn_stale_after. A sibling thread with its own DB connection beats heartbeat_at until the
    # block returns; a fenced beat means the turn was reclaimed, so it stops.
    def with_heartbeat
      interval = Xeno.config.heartbeat_interval.to_f
      # A non-positive interval (turn_stale_after 0 in tests) means every heartbeat is already stale
      # — a beater would just hammer the DB.
      return yield unless interval.positive?

      stop = Thread::Queue.new
      beater = Thread.new do
        loop do
          break if stop.pop(timeout: interval)
          break unless beat_quietly
        end
      end
      yield
    ensure
      if beater
        stop.push(:stop)
        beater.join(2)
      end
    end

    def beat_quietly
      ActiveRecord::Base.connection_pool.with_connection { turn.heartbeat!(token) }
      true
    rescue Xeno::Fenced
      false
    rescue StandardError
      true # a transient DB hiccup must not kill the beat
    end

    def stringify_result(result)
      content, _attachments = RubyLLM::Tool.split_result(result)
      content
    end

    def generate_step
      enforce_budgets!
      step_index = turn.record_step!(token)
      session.emit("model.started", { turn_id: turn.id, step: step_index })
      usage_before = @chat.ruby_llm_usages.maximum(:id)

      # A channel that streams (Slack post-then-edit) gets the deltas; the sink is a failable nicety
      # and never touches the turn's fate.
      streamer = Channels.streamer_for(session)
      response = begin
        ActiveSupport::Notifications.instrument("xeno.step", turn_id: turn.id, step: step_index) do
          with_heartbeat do
            with_memory_recall do
              if streamer
                @chat.generate { |chunk| streamer.push(chunk) }
              else
                @chat.generate
              end
            end
          end
        end
      rescue StandardError => e
        settle_raised_model_call(step_index, usage_before, e)
        raise
      end

      session.emit("model.settled", {
        turn_id: turn.id, step: step_index, outcome: "completed",
        tool_calls: (response.tool_calls || {}).values.map { |c| { id: c.id, name: c.name } }
      })
      emit_usage(step_index, usage_before)

      if response.tool_call?
        response.tool_calls.each_value do |call|
          session.emit("call.requested",
                       { turn_id: turn.id, step: step_index, call_id: call.id }.merge(requested_call(call)))
        end
      else
        emit_completion_events(response)
        # The streamer writes the durable final text into its message; when that lands, the
        # completion post would be a duplicate.
        @stream_delivered = true if streamer&.finish(response.content)
      end

      response
    end

    # Budgets are checked before each model call, from the per-attempt usage ledger (retries
    # included). The call that crosses a cap finishes — usage is only known afterwards — and the
    # next call trips. Checked here rather than at claim so a pure-replay turn still settles.
    def enforce_budgets!
      check_budget_axis!("input", :input_tokens, Xeno.config.max_input_tokens_per_session)
      check_budget_axis!("output", :output_tokens, Xeno.config.max_output_tokens_per_session)
    end

    def check_budget_axis!(axis, column, global)
      limit = definition.config.token_limit(column, global)
      return unless limit

      used = @chat.ruby_llm_usages.sum(column).to_i
      raise Xeno::BudgetExceeded.new(axis: axis, used: used, limit: limit) if used >= limit
    end

    # A model call that raised still ends: cancelled when the turn was cancelled, failed with the
    # error otherwise. Whatever its attempts recorded is reported either way.
    def settle_raised_model_call(step_index, usage_before, error)
      data = { turn_id: turn.id, step: step_index }
      if error.is_a?(RubyLLM::CancelledError)
        data[:outcome] = "cancelled"
      else
        data.merge!(outcome: "failed", error: error.message)
      end
      session.emit("model.settled", data)
      emit_usage(step_index, usage_before)
    end

    # usage.recorded: what the model call that just ended added to the usage ledger, every attempt
    # summed, in the shape of the session's usage summary. Nothing when it recorded no rows.
    def emit_usage(step_index, usage_before)
      usage = session.usage_summary(after: usage_before)
      session.emit("usage.recorded", { turn_id: turn.id, step: step_index }.merge(usage)) if usage[:entries].positive?
    end

    def emit_completion_events(message)
      if message.thinking&.text.present?
        session.emit("reasoning.completed", { turn_id: turn.id, thinking: message.thinking.text })
      end
      session.emit("message.completed", { turn_id: turn.id, content: message.content })
    end

    # Completing and joining a message both take the session row lock first, so a message that
    # joins at the last moment is never stranded: the turn goes round once more instead (false).
    def complete_turn
      completed = ActiveRecord::Base.transaction do
        session.reload(lock: true)
        next false if session.pending_messages.where(turn_id: turn.id).exists?

        turn.fenced_update!(token, status: "completed", heartbeat_at: Time.current)
        session.emit_turn_settled(turn, "completed")
        true
      end
      return false unless completed

      deliver_final_answer
      maybe_stage_compaction
      advance_session
      true
    end

    # Channel delivery (Slack thread reply, etc.) — a failable nicety; the durable truth is already
    # in the transcript and events. Skipped when a streamer already delivered this reply
    # (post-then-edit).
    def deliver_final_answer
      return if @stream_delivered

      final = @chat.messages_association.where(role: "assistant").order(:id).last
      Channels.deliver_completion(session, final.content) if final&.content.present?
    end

    # After a terminal turn: fold queued messages into the next turn and chain the next pending
    # turn's job — completion is what wakes later turns. A session retired mid-turn stops advancing.
    def advance_session
      return unless session.reload.active?

      session.drain_pending_messages!(definition: definition)
      session.turns.where(status: "pending").order(:sequence).first&.enqueue!
    end

    # Parking: the pending actions are recorded, the turn waits, and the job ends — no process
    # waits. Input resolution enqueues the resume; queued messages become a staged (deferred) next
    # turn immediately. The waits, turn.paused and the debt for the channel's input request
    # commit together, under the session row lock that resolving, reset and arriving messages
    # take first; the request is delivered after the commit. A session closed while this turn ran
    # does not wait again: the turn cancels instead. A message that joined this turn while it ran
    # withdraws the prompts instead, as it would on a parked turn, and the turn goes on
    # (:withdrawn).
    def park_turn(actions = [])
      parked = ActiveRecord::Base.transaction do
        raise ActiveRecord::Rollback unless session.reload(lock: true).active?

        if session.pending_messages.where(turn_id: turn.id).exists?
          turn.heartbeat!(token)
          session.withdraw_open_inputs!(turn)
          next :withdrawn
        end

        turn.fenced_update!(token, status: "waiting", heartbeat_at: Time.current)
        session.update!(status: "waiting")
        session.emit("turn.paused", { turn_id: turn.id })
        Channels.owe_input_request!(turn) if actions.any?
        :parked
      end
      return cancel_turn(reason: "session closed") unless parked
      return parked if parked == :withdrawn

      session.drain_pending_messages!(definition: definition)
      Channels.deliver_owed_input_request(turn, actions) if actions.any?
      :parked
    end

    def fail_schedule_park
      session.settle_unanswered_tool_calls!(turn, reason: "schedule runs cannot wait for human input")
      fail_turn(Xeno::Error.new("schedule run required human input (approval or question)"))
    end

    def cancel_turn(reason: "cancelled by user")
      session.settle_unanswered_tool_calls!(turn, reason: reason)
      turn.fenced_update!(token, status: "cancelled")
      session.emit_turn_settled(turn, "cancelled")
      advance_session
      :cancelled
    end

    def fail_turn(error)
      turn.fenced_update!(token, status: "failed", error: { "class" => error.class.name, "message" => error.message })
      session.emit_turn_settled(turn, "failed", error: error.message)
      advance_session
    end

    # Transient failure: count it, hand the claim back (status pending) so the retry can claim
    # immediately, and let the error propagate to the queue's retry machinery.
    def release_for_retry(error)
      turn.release_for_retry!(token, error)
    rescue Xeno::Fenced
      nil
    end

    # Between steps, a stopping worker hands the turn back instead of dying mid-step and waiting out
    # stale-heartbeat reclaim. Every move so far is checkpointed, so the next worker fast-forwards.
    def checkpoint_shutdown!
      raise Xeno::Interrupted, "worker is shutting down" if stopping?
    end

    # A running turn is cancelled through the chat's persisted `cancelled` flag, set from another
    # process. The runner reads it itself before each model call (and after a compaction's summary
    # call) and before each tool call it would run or park: RubyLLM reads it only at its own
    # checkpoints and at most once a second, so a fast turn would run to the end. It only reads:
    # clearing would be a write no claim token fences, and the next claim clears the flag anyway.
    def checkpoint_cancel!
      raise RubyLLM::CancelledError if Chat.uncached { Chat.where(id: @chat.id).pick(:cancelled) }
    end

    def stopping?
      check = Xeno.config.stopping_check
      return !!check.call if check

      TurnJob.queue_adapter.stopping?
    rescue NoMethodError
      false # an adapter without the probe never interrupts
    end

    # Not a failure and not crash evidence: the claim is released with the ladder untouched and the
    # turn re-enqueues itself. A lost re-enqueue is caught by the reaper's stale-pending sweep.
    def interrupt_turn
      turn.fenced_update!(token, status: "pending", heartbeat_at: Time.current)
      turn.enqueue!
    rescue Xeno::Fenced
      nil
    end
  end
end
