# frozen_string_literal: true

require "test_helper"

class DevUiTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    ENV["XENO_DEV_ROUTES"] = "1"
  end

  teardown do
    ENV.delete("XENO_DEV_ROUTES")
  end

  test "hidden outside development" do
    ENV.delete("XENO_DEV_ROUTES")
    get "/agent/dev"
    assert_response :not_found
  end

  test "chat arc: create, park, approve from the UI, reply" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body)
        FakeLLM.text("charged!")
      elsif FakeLLM.last_user_content(body).to_s.include?("charge")
        FakeLLM.tool_call("charge_card", { amount_cents: 100 }, id: "call_devui_#{FakeLLM.tool_result_count(body)}")
      else
        FakeLLM.text("hello from the fake")
      end
    end

    get "/agent/dev"
    assert_response :success
    # (No emptiness assertion: the shared test DB may carry committed rows
    # from the non-transactional kill/demo tests.)

    # New chat that parks on the gated dummy tool.
    perform_enqueued_jobs do
      post "/agent/dev/sessions", params: { message: "charge me please" }
    end
    session = Xeno::Session.order(:id).last
    follow_redirect!
    assert_response :success
    assert_match(/waiting on you/, response.body)
    assert_match(/charge_card/, response.body)
    assert_match(/Approve/, response.body)
    # The approval card: clamped label, HTML-escaped preview, raw arguments as the record.
    assert_match(/charge_card\(.*amount_cents/, response.body)
    assert_match(/charge 100 cents &lt;irreversible&gt;/, response.body)
    assert_match(/the record of what you approve/, response.body)

    # Approve from the UI.
    action = Xeno::Action.joins(:turn).where(xeno_turns: { session_id: session.id }).sole
    perform_enqueued_jobs do
      post "/agent/dev/sessions/#{session.id}/inputs",
        params: { action_id: action.id, decision: "approve" }
    end
    follow_redirect!
    assert_match(/charged!/, response.body)
    refute_match(/waiting on you/, response.body)

    # Follow-up message from the reply box.
    perform_enqueued_jobs do
      post "/agent/dev/sessions/#{session.id}/messages", params: { message: "thanks" }
    end
    follow_redirect!
    assert_match(/hello from the fake/, response.body)

    # The index lists it.
    get "/agent/dev"
    assert_match(/session/, response.body)
    assert_match(/open/, response.body)
  end

  test "a reply that says approve answers the approval, and a reply that answers nothing withdraws it" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_in_current_turn?(body) || FakeLLM.last_user_content(body) == "never mind"
        FakeLLM.text("after: #{FakeLLM.last_user_content(body)}")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 100 }, id: "call_devui_word_#{SecureRandom.hex(4)}")
      end
    end
    perform_enqueued_jobs { post "/agent/dev/sessions", params: { message: "charge me please" } }
    session = Xeno::Session.order(:id).last

    perform_enqueued_jobs { post "/agent/dev/sessions/#{session.id}/messages", params: { message: "Approve" } }
    approved = session.turns.sole.actions.order(:id).first
    assert_equal [ "completed", { "user" => "dev-ui" } ], [ approved.status, approved.resolved_by ]
    assert_equal "after: charge me please", session.chat.messages_association.order(:id).last.content

    perform_enqueued_jobs { post "/agent/dev/sessions/#{session.id}/messages", params: { message: "charge again" } }
    perform_enqueued_jobs { post "/agent/dev/sessions/#{session.id}/messages", params: { message: "never mind" } }
    withdrawn = session.turns.order(:sequence).last.actions.sole
    assert_equal "denied", withdrawn.status
    assert withdrawn.output["withdrawn"]
    assert_equal "after: never mind", session.chat.messages_association.order(:id).last.content
  end

  test "the approval buttons show the approval options, and each label answers as a reply" do
    options = [ { id: "approve", label: "Run it", decision: "approved" }, { id: "deny", label: "Skip", decision: "denied" } ]
    stub_const(Xeno::Inputs, :APPROVAL_OPTIONS, options) do
      start_fake_llm do |body|
        if FakeLLM.tool_result_in_current_turn?(body)
          FakeLLM.text("charged!")
        else
          FakeLLM.tool_call("charge_card", { amount_cents: 100 }, id: "call_devui_labels")
        end
      end
      perform_enqueued_jobs { post "/agent/dev/sessions", params: { message: "charge me please" } }
      session = Xeno::Session.order(:id).last

      get "/agent/dev/sessions/#{session.id}"
      buttons = css_select("form.inline").select { |form| form.at_css("input[name=decision]") }.map do |form|
        [ form.at_css("input[type=submit]")["value"], form.at_css("input[name=decision]")["value"] ]
      end
      assert_equal [ [ "Run it", "approve" ], [ "Skip", "deny" ] ], buttons
      assert_equal %w[approved denied], buttons.map { |label, _id| Xeno::Inputs.match_decision(label) },
        "what each button shows is accepted as a text answer"

      perform_enqueued_jobs { post "/agent/dev/sessions/#{session.id}/messages", params: { message: "Run it" } }
      assert_equal "completed", session.turns.sole.actions.sole.status
    end
  end

  test "the live event list listens to every event in the vocabulary" do
    start_fake_llm
    perform_enqueued_jobs { post "/agent/dev/sessions", params: { message: "hi" } }
    get "/agent/dev/sessions/#{Xeno::Session.order(:id).last.id}"

    assert_includes response.body, "#{Xeno::Event::TYPES.to_json}.forEach"
    assert_includes response.body, %(var reloadTypes = ["turn.settled", "turn.paused", "message.completed"];)
  end

  test "the dev UI cannot answer an approval someone else asked for" do
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("charged!")
      else
        FakeLLM.tool_call("charge_card", { amount_cents: 100 }, id: "call_devui_foreign")
      end
    end
    session = nil
    perform_enqueued_jobs do
      session = Xeno::Session.start!(message: "charge me", channel: "http", principal: { "user" => "alice" })
    end
    action = Xeno::Action.joins(:turn).where(xeno_turns: { session_id: session.id }).sole

    post "/agent/dev/sessions/#{session.id}/inputs", params: { action_id: action.id, decision: "approve" }
    assert_response :forbidden
    assert_equal "only the person who asked can answer this", response.body
    assert_equal "pending_approval", action.reload.status
  end

  test "message content renders escaped, and the page loads tool calls without a query per message" do
    start_fake_llm do |body|
      if FakeLLM.tool_result_count(body) >= 3
        FakeLLM.text("done <a href=\"http://example.test/phish\">click</a>")
      else
        FakeLLM.tool_call("get_weather", { city: "<img src=\"http://example.test/beacon\">" },
                          id: "call_devui_html_#{FakeLLM.tool_result_count(body)}")
      end
    end
    perform_enqueued_jobs do
      post "/agent/dev/sessions", params: { message: "weather please" }
    end
    session = Xeno::Session.order(:id).last

    queries = []
    counter = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("ruby_llm_tool_calls") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      get "/agent/dev/sessions/#{session.id}"
    end
    assert_response :success
    assert_no_match(/<img src=/, response.body, "a tool result's HTML is text, not markup")
    assert_no_match(%r{<a href="http://example.test/phish"}, response.body)
    assert_match(/&lt;a href=/, response.body)
    assert_equal 1, queries.size, "tool calls load in one query for the whole page"
  end

  test "question actions render an answer box" do
    start_fake_llm do |body|
      if FakeLLM.tool_result?(body)
        FakeLLM.text("noted")
      else
        FakeLLM.tool_call("ask_question", { question: "Which color?" }, id: "call_devui_q")
      end
    end

    perform_enqueued_jobs do
      post "/agent/dev/sessions", params: { message: "pick a color" }
    end
    session = Xeno::Session.order(:id).last
    get "/agent/dev/sessions/#{session.id}"
    assert_match(/Which color\?/, response.body)
    assert_match(/Answer/, response.body)

    action = Xeno::Action.joins(:turn).where(xeno_turns: { session_id: session.id }).sole
    perform_enqueued_jobs do
      post "/agent/dev/sessions/#{session.id}/inputs",
        params: { action_id: action.id, answer: "blue" }
    end
    follow_redirect!
    assert_match(/noted/, response.body)
  end
end
