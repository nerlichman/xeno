# frozen_string_literal: true

require "xeno/test_helper/fake_llm"
require "xeno/test_helper/fake_slack"

module Xeno
  # Test support for apps built on xeno: a scripted fake model and assertions for the
  # park/resume arc. Require it from your test_helper and include the module:
  #
  #   require "xeno/test_helper"
  #
  #   class ActiveSupport::TestCase
  #     include Xeno::TestHelper
  #   end
  #
  # Then script the model per test and drive the agent like production does:
  #
  #   start_fake_llm do |body|
  #     if Xeno::FakeLLM.tool_result?(body)
  #       Xeno::FakeLLM.text("Charged!")
  #     else
  #       Xeno::FakeLLM.tool_call("charge_card", { amount_cents: 4200 })
  #     end
  #   end
  #
  #   session = nil
  #   perform_enqueued_jobs do
  #     session = Xeno::Session.start!(message: "charge me", principal: { "user" => "test" })
  #   end
  #   action = assert_parked(session, tool: "charge_card")
  #   perform_enqueued_jobs { Xeno::Inputs.approve!(action, principal: { "user" => "test" }) }
  #   assert_equal "Charged!", agent_reply(session)
  #
  # The full walkthrough, including pointing your agent at the fake model, lives in
  # docs/testing.md.
  module TestHelper
    # Boots a Xeno::FakeLLM scripted by the block, points RubyLLM's Ollama api base at it, and
    # stops it after the test, putting the api base back the way the test found it. Returns the
    # fake (see #requests for what the model was sent).
    def start_fake_llm(&script)
      fake = Xeno::FakeLLM.new(&script).start
      @xeno_ollama_api_base = RubyLLM.config.ollama_api_base unless @xeno_fake_llms
      (@xeno_fake_llms ||= []) << fake
      RubyLLM.configure { |c| c.ollama_api_base = fake.url }
      fake
    end

    # Asserts the session is parked awaiting input and returns the pending action (the oldest,
    # when several block). +tool:+ pins the expected tool name — for connection calls that is
    # the qualified <connection>__<tool> name.
    def assert_parked(session, tool: nil)
      assert_equal "waiting", session.reload.status, "expected the session to be parked (waiting)"
      pending = Xeno::Action.joins(:turn)
                            .where(xeno_turns: { session_id: session.id }, status: "pending_approval")
                            .order(:id)
      assert pending.any?, "expected a pending_approval action"
      action = pending.first
      assert_equal tool, action.tool_name, "parked on a different tool" if tool
      action
    end

    # The agent's latest reply: the last assistant message with content, nil before any.
    def agent_reply(session)
      session.chat.messages_association
             .where(role: "assistant").where.not(content: [ nil, "" ])
             .order(:id).last&.content
    end

    # Asserts the session's latest turn ended in +status+ (default "completed") and returns it.
    def assert_turn_finished(session, status: "completed")
      turn = session.turns.order(:sequence).last
      assert_equal status, turn.reload.status
      turn
    end

    def after_teardown # :nodoc:
      if @xeno_fake_llms
        @xeno_fake_llms.each(&:stop)
        RubyLLM.configure { |c| c.ollama_api_base = @xeno_ollama_api_base }
        @xeno_fake_llms = nil
      end
      super
    end
  end
end
