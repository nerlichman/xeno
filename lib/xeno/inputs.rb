# frozen_string_literal: true

module Xeno
  # Resolves parked work: approvals, denials, and question answers. Each resolution updates its
  # action; when nothing on the turn still awaits input, the turn flips back to pending and the
  # resume job enqueues. A parked session holds no process — this is the only way back in.
  #
  # Approvals answer to one rule on every door (Slack, HTTP, the dev UI): without an +approvers+
  # policy on the tool or connection, only the requester, the principal of the turn that asked,
  # may answer. With one, the policy alone decides, and it may include the requester or not. A
  # turn without a principal (single-tenant mode) skips the check. Questions take any answer.
  module Inputs # :nodoc:
    # What an approval offers, in the order its card shows them: the id a structured answer names,
    # the label on the button, and the decision it records. The Slack card, its text fallback and
    # the dev UI show these labels and numbers, and a text answer matches them.
    APPROVAL_OPTIONS = [
      { id: "approve", label: "Approve", decision: "approved" },
      { id: "deny", label: "Deny", decision: "denied" }
    ].freeze

    module_function

    def approve!(action, principal: nil, definition: Xeno.definition)
      resolve(action, principal, definition, "approved") do
        action.update!(status: "approved", resolved_at: Time.current, resolved_by: principal)
        mirror_decision(action, "approved")
      end
    end

    def deny!(action, reason: nil, principal: nil, definition: Xeno.definition)
      resolve(action, principal, definition, "denied") do
        content = JSON.generate({ denied: true, reason: reason || "denied by user" })
        action.update!(
          status: "denied",
          output: { "content" => content },
          resolved_at: Time.current,
          resolved_by: principal
        )
        mirror_decision(action, "denied")
      end
    end

    def answer!(action, answer, principal: nil, definition: Xeno.definition)
      raise ArgumentError, "not a question: #{action.tool_name}" unless action.kind == "question"

      resolve(action, principal, definition, "answered") do
        action.update!(
          status: "completed",
          output: { "content" => JSON.generate({ answer: answer }) },
          resolved_at: Time.current,
          resolved_by: principal
        )
      end
    end

    # Whether +principal+ may answer +action+: a turn without a principal lets anyone; with an
    # approvers policy the policy alone decides; otherwise only the requester may.
    def permitted?(action, principal, definition: Xeno.definition)
      requester = action.requester
      return true if requester.nil?
      return approver?(action, principal, definition: definition) if approvers_policy(action.tool_name, definition)

      same_principal?(requester, principal)
    end

    # Whether the tool's or connection's approvers policy lets +principal+ answer +action+, false
    # when there is none. A raising policy refuses.
    def approver?(action, principal, definition: Xeno.definition)
      policy = approvers_policy(action.tool_name, definition)
      return false unless policy

      context = ApprovalContext.new(
        session: action.turn.session, turn: action.turn,
        tool_name: action.tool_name, arguments: action.input,
        principal: action.requester, responder: principal.as_json
      )
      policy.call(context) ? true : false
    rescue StandardError => e
      Rails.logger.warn("xeno: approvers policy for #{action.tool_name} raised #{e.class}: #{e.message} — refused")
      false
    end

    # Slack identities are a user in a workspace; the rest compare whole, the way session
    # ownership does.
    def same_principal?(requester, responder)
      requester = requester.as_json
      responder = responder.as_json
      return requester == responder unless requester.is_a?(Hash) && requester["type"] == "slack"

      responder.is_a?(Hash) && responder["type"] == "slack" &&
        requester.values_at("user_id", "team_id") == responder.values_at("user_id", "team_id")
    end

    # The answer +text+ gives to a question: any text for a free-form one; for one with choices,
    # the choice it names by 1-based number or by label, ignoring case. nil when it answers
    # nothing.
    def match_answer(action, text)
      choices = Array(action.input&.dig("choices")).map(&:to_s)
      return text if choices.empty?

      normalized = text.strip
      if normalized.match?(/\A\d+\z/)
        index = normalized.to_i
        return choices[index - 1] if index.between?(1, choices.size)
      end

      choices.find { |choice| choice.casecmp?(normalized) }
    end

    # The decision +text+ gives an approval: the option it names by id, by label or by 1-based
    # number, ignoring case and surrounding whitespace. nil when it names none.
    def match_decision(text)
      answer = text.to_s.strip
      option =
        if answer.match?(/\A\d+\z/)
          APPROVAL_OPTIONS[answer.to_i - 1] if answer.to_i.between?(1, APPROVAL_OPTIONS.size)
        else
          APPROVAL_OPTIONS.find { |opt| answer.casecmp?(opt[:id]) || answer.casecmp?(opt[:label]) }
        end
      option&.dig(:decision)
    end

    def approvers_policy(tool_name, definition)
      tool_class = definition.tools[tool_name.to_s] || MemorySlot.tool_for(definition, tool_name)
      return tool_class.approvers if tool_class.respond_to?(:approvers)
      return nil unless definition.respond_to?(:connections) && definition.connections.any?

      connection, = Connections.resolve(definition, tool_name)
      connection&.approvers
    end

    # The action row stays authoritative (kind, payload, who, when); the decision is mirrored onto
    # the standard tool-call column so any RubyLLM-aware tooling reads it natively. Questions have
    # no place there and are not mirrored.
    def mirror_decision(action, decision)
      return unless action.kind == "tool"

      record = RubyLLM::ActiveRecord::ToolCall.find_by(tool_call_id: action.tool_call_id)
      record&.update!(approval: decision)
    end

    # Guards the session, the state and the responder, applies the resolution, emits
    # interaction.settled with its +outcome+ and the responder, and resumes when the turn has
    # nothing left to wait for. The guards read locked rows, the session's first as parking and
    # reset do, so a reset or another door that got there first is seen. Resolution, event, status
    # flip, and resume enqueue commit in one transaction, so on a DB-backed queue a crash cannot
    # separate "approved" from "job exists". Backends that defer or lose the enqueue fall back to
    # the reaper.
    def resolve(action, principal, definition, outcome)
      ActiveRecord::Base.transaction do
        session = Session.lock.find(action.turn.session_id)
        action.lock!
        raise Xeno::SessionClosed unless session.active?
        unless action.status == "pending_approval"
          raise Xeno::Error, "action #{action.id} is not awaiting input (status: #{action.status})"
        end
        if action.kind == "tool" && !permitted?(action, principal, definition: definition)
          raise Xeno::ResponderRefused
        end

        yield
        session.emit("interaction.settled",
                     action.interaction_event_data.merge(outcome: outcome, responder: principal.as_json))
        resume_turn(action.turn)
      end
      action
    end

    # Resuming with unanswered inputs would generate against partial tool results — an invalid
    # provider state the runner would re-park on. Wake it only when everything is resolved.
    def resume_turn(turn)
      return if turn.actions.where(status: "pending_approval").exists?

      # Resumes are human-driven and unbounded — counted apart from the failure `attempts` so
      # approvals can never poison the turn.
      resumed = Turn.where(id: turn.id, status: "waiting")
                    .update_all("status = 'pending', resumes = resumes + 1")
      return unless resumed == 1

      turn.session.update!(status: "running") if turn.session.status == "waiting"
      turn.enqueue!
      turn
    end
  end
end
