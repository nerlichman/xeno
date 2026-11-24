# frozen_string_literal: true

module Xeno
  # Messages that arrived while a turn was running, each with the +principal+ that sent it.
  # Drained into the next turns when the session parks or the turn completes.
  class PendingMessage < ApplicationRecord
    belongs_to :session, class_name: "Xeno::Session"
  end
end
