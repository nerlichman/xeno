# frozen_string_literal: true

module Xeno
  # One requested tool call: the durability checkpoint and the approval state. A running action has
  # started its tool body; a completed one ran and its result is in the transcript, committed in
  # one transaction, so replay can trust either signal. A running action found on replay never
  # runs again: it settles as interrupted, with INTERRUPTED_RESULT as its result.
  class Action < ApplicationRecord
    enum :status, %w[pending pending_approval approved running denied completed failed interrupted].index_with(&:itself),
         validate: true
    enum :kind, %w[tool question].index_with(&:itself), prefix: true, validate: true

    # What the model reads for a call that started and never recorded a result.
    INTERRUPTED_RESULT = JSON.generate({
      interrupted: true,
      error: "The call did not finish, so its outcome is unknown: it may have partly run, or may still be running. " \
             "Check before repeating any side effect."
    })

    belongs_to :turn, class_name: "Xeno::Turn"

    # +tool_name+/+input+ override what the row records: connection calls store the qualified
    # remote tool name and the model-authored arguments instead of the connection_call wrapper.
    def self.record!(turn, tool_call, kind: "tool", tool_name: nil, input: nil)
      find_or_create_by!(turn: turn, tool_call_id: tool_call.id) do |action|
        action.tool_name = tool_name || tool_call.name
        action.kind = kind
        action.input = input || tool_call.arguments
      end
    end

    # The principal whose turn asked for this call.
    def requester
      turn.principal
    end

    # The data of the call.settled event for +call+; +action+ may be nil for a call that never got
    # a row. A denial a new message caused settles as withdrawn.
    def self.settled_event_data(turn, call, action, outcome)
      outcome = "withdrawn" if outcome == "denied" && action&.output&.dig("withdrawn")
      { turn_id: turn.id, call_id: call.id, tool: action&.tool_name || call.name, outcome: outcome }
    end

    # The data every event of this action's interaction carries: an approval or a question, for
    # which call.
    def interaction_event_data
      { turn_id: turn_id, action_id: id, call_id: tool_call_id,
        kind: kind_question? ? "question" : "approval", tool: tool_name }
    end
  end
end
