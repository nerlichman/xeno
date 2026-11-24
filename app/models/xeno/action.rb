# frozen_string_literal: true

module Xeno
  # One requested tool call: the durability checkpoint and the approval state. A completed action
  # means executed and its result is in the transcript — committed in one transaction, so replay can
  # trust either signal.
  class Action < ApplicationRecord
    enum :status, %w[pending pending_approval approved denied completed failed].index_with(&:itself), validate: true
    enum :kind, %w[tool question].index_with(&:itself), prefix: true, validate: true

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

    # The principal whose turn asked for this call. Turns carry no principal of their own yet,
    # so this is the session's.
    def requester
      turn.session.principal
    end
  end
end
