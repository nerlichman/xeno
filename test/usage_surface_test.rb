# frozen_string_literal: true

require "test_helper"

# The per-session usage surface: one endpoint and a dev UI panel, both reading the same
# per-attempt ledger the budgets enforce.
class UsageSurfaceTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    Xeno.config.authenticate = ->(request) do
      case request.headers["Authorization"]
      when "Bearer test-key" then { "user" => "api-client" }
      when "Bearer other-key" then { "user" => "someone-else" }
      end
    end
  end

  teardown do
    Xeno.config.authenticate = nil
  end

  AUTH = { "Authorization" => "Bearer test-key" }.freeze

  test "the endpoint sums tokens and cost from the ledger" do
    start_fake_llm { |_body| FakeLLM.text("hi", usage: { prompt: 900, completion: 40 }) }
    perform_enqueued_jobs do
      post "/agent/v1/sessions", params: { message: "hello" }, as: :json, headers: AUTH
    end
    session_id = JSON.parse(response.body)["session_id"]
    session = Xeno::Session.find(session_id)

    perform_enqueued_jobs do
      post "/agent/v1/sessions/#{session_id}/messages",
        params: { message: "again", continuation_token: session.continuation_token },
        as: :json, headers: AUTH
    end

    # The fake provider prices nothing; stamp a cost on one ledger row to prove cost summing.
    session.chat.ruby_llm_usages.order(:id).last.update!(total_cost: 0.0125)

    get "/agent/v1/sessions/#{session_id}/usage", headers: AUTH
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 1800, body["input_tokens"], "two calls at 900 prompt tokens each"
    assert_equal 80, body["output_tokens"]
    assert_equal 2, body["entries"]
    assert_in_delta 0.0125, body["total_cost"]
    assert_equal "running", body["status"]
  end

  test "usage is ownership-guarded like every session endpoint" do
    start_fake_llm { |_body| FakeLLM.text("hi") }
    perform_enqueued_jobs do
      post "/agent/v1/sessions", params: { message: "hello" }, as: :json, headers: AUTH
    end
    session_id = JSON.parse(response.body)["session_id"]

    get "/agent/v1/sessions/#{session_id}/usage",
      headers: { "Authorization" => "Bearer other-key" }
    assert_response :not_found, "a foreign principal sees the same 404 as a missing id"
  end

  test "the dev UI shows the usage panel" do
    ENV["XENO_DEV_ROUTES"] = "1"
    start_fake_llm { |_body| FakeLLM.text("hi", usage: { prompt: 123, completion: 7 }) }

    perform_enqueued_jobs do
      post "/agent/dev/sessions", params: { message: "hello" }
    end
    follow_redirect!

    assert_match(/Usage/, response.body)
    assert_match(/123.*in/m, response.body)
    assert_match(/1 call/, response.body)
  ensure
    ENV.delete("XENO_DEV_ROUTES")
  end
end
