# frozen_string_literal: true

module Xeno
  # Messages that arrived while a turn was active, each with the +principal+ that sent it. One
  # with a +turn+ joined that turn and waits for its next model call; the rest wait for the turn
  # to end and drain into the next turns when the session parks or the turn ends.
  class PendingMessage < ApplicationRecord
    belongs_to :session, class_name: "Xeno::Session"
    belongs_to :turn, class_name: "Xeno::Turn", optional: true
  end
end
