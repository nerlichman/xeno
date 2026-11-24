# frozen_string_literal: true

module Xeno
  # What approval and approvers lambdas get to look at. +principal+ is the requester, the
  # principal of the turn that asked; +responder+ is set only for an approvers policy, to the
  # principal answering the approval.
  ApprovalContext = Struct.new(:session, :turn, :tool_name, :arguments, :principal, :responder, keyword_init: true)
end
