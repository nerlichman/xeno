# frozen_string_literal: true

module Xeno
  class Error < StandardError; end

  # Raised when a fenced write discovers its claim was reaped — the runner is a zombie and must
  # abort without touching anything else.
  class Fenced < Error; end

  # Raised (internally) to park the turn: pending actions need human input. Never RubyLLM's cancel
  # — its cleanup destroys in-flight rows.
  class Parked < Error
    attr_reader :actions

    def initialize(message = "turn parked awaiting input", actions: [])
      super(message)
      @actions = actions
    end
  end

  # Raised when someone other than the requester answers an approval and no +approvers+ policy
  # lets them. The approval stays pending.
  class ResponderRefused < Error
    def initialize(message = "only the person who asked can answer this")
      super
    end
  end

  # Raised when an input arrives for a session that has ended (reset): nothing it asked for can
  # be answered any more.
  class SessionClosed < Error
    def initialize(message = "this session was closed")
      super
    end
  end

  # Raised instead of starting a turn when RubyLLM cannot build the agent's model because its
  # provider is missing a setting, usually an API key. The message says what to set and where.
  class ProviderNotConfigured < Error; end

  # A tool call may have taken effect without returning: a connection call that timed out, or
  # whose connection broke, after its request reached the server. The runner settles the call as
  # interrupted, as it does a call cut off by a crash, and never sends it again.
  class OutcomeUnknown < Error; end

  # The per-turn runaway guard tripped.
  class MaxStepsExceeded < Error; end

  # A resolve iteration left the unanswered tool calls exactly as it found them: the answers are
  # not sticking to their calls, and another iteration would read the same transcript and do the
  # same nothing. Deterministic turn failure instead of a loop spinning at full CPU.
  class NoProgress < Error; end

  # A session token budget is spent: raised BEFORE the model call that would overspend.
  # Deterministic turn failure; reset recovers the session.
  class BudgetExceeded < Error
    attr_reader :axis, :used, :limit

    def initialize(axis:, used:, limit:)
      @axis = axis
      @used = used
      @limit = limit
      super("session #{axis} token budget exceeded (#{used}/#{limit})")
    end
  end

  # Raised between runner steps when the worker is shutting down gracefully: the turn releases its
  # claim and re-enqueues itself so the next worker resumes it promptly. Not a failure — it never
  # counts against the poison ladder.
  class Interrupted < Error; end
end
