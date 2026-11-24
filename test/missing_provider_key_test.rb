# frozen_string_literal: true

require "test_helper"
require "xeno/info"

# An agent whose model's provider has no API key answers every door with the setup steps instead
# of a raw 500, and no turn starts. The agent here runs an OpenAI model.
class MissingProviderKeyTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  SECRET = "test-signing-secret".freeze
  OPENAI = { provider: :openai, assume_model_exists: true }.freeze

  class Gated < Xeno::Tool
    description "Needs approval."
    approval :always

    class << self
      attr_accessor :runs
    end

    def execute
      Gated.runs += 1
      { ok: true }
    end
  end

  setup do
    Gated.runs = 0
    @openai_key = RubyLLM.config.openai_api_key
    @openai_base = RubyLLM.config.openai_api_base
    RubyLLM.configure { |c| c.openai_api_key = nil }
    @definition = TestDefinition.new(model: "gpt-test", model_options: OPENAI)
    Xeno.instance_variable_set(:@definition, @definition)
  end

  teardown do
    RubyLLM.configure do |c|
      c.openai_api_key = @openai_key
      c.openai_api_base = @openai_base
    end
    Xeno.reset_definition!
    Xeno.config.authenticate = nil
    ENV.delete("XENO_DEV_ROUTES")
  end

  def assert_setup_steps(text)
    assert_match(/runs on OpenAI/, text)
    assert_match(/OPENAI_API_KEY environment variable/, text)
    assert_match(%r{agent/agent\.rb: RubyLLM\.configure \{ \|c\| c\.openai_api_key = ENV\["OPENAI_API_KEY"\] \}}, text)
  end

  # A session whose first turn ran while the key was there; the key is gone afterwards.
  def idle_session(**options)
    RubyLLM.configure { |c| c.openai_api_key = "key-present-at-start" }
    session = Xeno::Session.open!(message: "hi", definition: @definition, **options)
    session.turns.sole.update!(status: "completed")
    RubyLLM.configure { |c| c.openai_api_key = nil }
    session
  end

  test "HTTP: a first message answers 503 with the setup steps and opens no session" do
    Xeno.config.authenticate = ->(_request) { { "user" => "api-client" } }

    assert_no_difference -> { Xeno::Session.count } do
      post "/agent/v1/sessions", params: { message: "hi" }, as: :json
    end

    assert_response :service_unavailable
    assert_setup_steps JSON.parse(response.body)["error"]
  end

  test "HTTP: a message that would start a turn answers 503 and stages nothing" do
    Xeno.config.authenticate = ->(_request) { { "user" => "api-client" } }
    session = idle_session(channel: "http", principal: { "user" => "api-client" }, continuation_token: "http:idle")

    assert_no_difference -> { session.turns.count } do
      post "/agent/v1/sessions/#{session.id}/messages",
        params: { message: "again", continuation_token: "http:idle" }, as: :json
    end

    assert_response :service_unavailable
    assert_setup_steps JSON.parse(response.body)["error"]
  end

  test "dev UI: a first message shows the setup steps and opens no session" do
    ENV["XENO_DEV_ROUTES"] = "1"

    assert_no_difference -> { Xeno::Session.count } do
      post "/agent/dev/sessions", params: { message: "hi" }
    end

    assert_response :service_unavailable
    assert_setup_steps response.body
  end

  test "Slack: a mention gets the setup steps in its thread and opens no session" do
    with_slack do |fake_slack|
      assert_no_difference -> { Xeno::Session.count } do
        perform_enqueued_jobs { signed_post(mention_event("<@BOT1> hi", ts: "7000.1")) }
      end

      reply = fake_slack.posts.sole
      assert_equal [ "C42", "7000.1" ], reply.values_at("channel", "thread_ts")
      assert_setup_steps reply["text"]
    end
  end

  test "Slack: a thread reply that would start a turn gets the setup steps and stages nothing" do
    with_slack do |fake_slack, channel|
      channel.thread_replies(true)
      session = idle_session(channel: "slack", principal: { "type" => "slack", "user_id" => "U7", "team_id" => "T1" },
                             continuation_token: "slack:C42:7100.1")

      assert_no_difference -> { session.turns.count } do
        perform_enqueued_jobs do
          signed_post({ type: "event_callback",
                        event: { type: "message", channel_type: "channel", text: "again", channel: "C42",
                                 ts: "7100.5", thread_ts: "7100.1", user: "U7", team: "T1" } })
        end
      end

      reply = fake_slack.posts.sole
      assert_equal [ "C42", "7100.1" ], reply.values_at("channel", "thread_ts")
      assert_setup_steps reply["text"]
    end
  end

  test "a worker without the key fails the turn with the setup steps, without retrying it" do
    RubyLLM.configure { |c| c.openai_api_key = "key-in-the-web-process" }
    session = Xeno::Session.open!(message: "hi", definition: @definition)
    RubyLLM.configure { |c| c.openai_api_key = nil }
    turn = session.turns.sole

    assert_equal :failed, Xeno::TurnRunner.new(turn, definition: @definition).run

    turn.reload
    assert_equal [ "failed", 0 ], [ turn.status, turn.attempts ]
    settled = session.events.where(event_type: "turn.settled").sole
    assert_equal "failed", settled.data["outcome"]
    assert_setup_steps settled.data["error"]
  end

  test "a worker without the key settles the approved call it resumed, so the next turn reads a whole transcript" do
    fake = start_fake_llm do |body|
      FakeLLM.tool_result?(body) ? FakeLLM.text("carried on") : FakeLLM.tool_call("gated", {}, id: "call_keyless_resume")
    end
    definition = TestDefinition.new(model: "gpt-test", tools: { "gated" => Gated },
                                    model_options: OPENAI.merge(protocol: :chat_completions))
    RubyLLM.configure { |c| c.openai_api_key = "key"; c.openai_api_base = fake.url }
    session = Xeno::Session.open!(message: "charge it", definition: definition)
    turn = session.turns.sole
    assert_equal :parked, Xeno::TurnRunner.new(turn, definition: definition).run
    action = turn.actions.sole
    Xeno::Inputs.approve!(action, definition: definition)

    RubyLLM.configure { |c| c.openai_api_key = nil }
    assert_equal :failed, Xeno::TurnRunner.new(turn.reload, definition: definition).run
    assert_equal [ "denied", 0 ], [ action.reload.status, Gated.runs ]
    assert_equal %w[denied], outcomes(session, "call.settled")

    RubyLLM.configure { |c| c.openai_api_key = "key" }
    retry_turn = session.reload.receive_message!("try again", definition: definition)
    assert_equal :completed, Xeno::TurnRunner.new(retry_turn, definition: definition).run
    assert FakeLLM.well_formed_tool_calls?(fake.requests.last), "the next turn sent a tool call without its result"
    assert_equal [ "carried on", 0 ], [ agent_reply(session), Gated.runs ]
  end

  test "xeno info warns while the model's provider has no key" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "instructions.md"), "Be helpful.")
      File.write(File.join(dir, "agent.rb"), 'Xeno.agent { model "gpt-test", provider: :openai, assume_model_exists: true }')
      definition = Xeno::AgentDefinition.load(Pathname(dir), name: "test")

      assert_setup_steps Xeno::Info.render(definition)[/\[WARNING\] .*/]

      RubyLLM.configure { |c| c.openai_api_key = "configured" }
      refute_match(/Diagnostics:/, Xeno::Info.render(definition))
    end
  end

  private

  def with_slack
    fake_slack = FakeSlack.new.start
    channel = Xeno.channel(:slack) do
      signing_secret SECRET
      bot_token "xoxb-test-token"
    end
    channel.api_base(fake_slack.url)
    yield fake_slack, channel
  ensure
    fake_slack&.stop
    Xeno::Channels.registry.delete(:slack)
  end

  def signed_post(payload)
    body = JSON.generate(payload)
    timestamp = Time.now.to_i
    signature = "v0=#{OpenSSL::HMAC.hexdigest('sha256', SECRET, "v0:#{timestamp}:#{body}")}"
    post "/agent/v1/channels/slack/events", params: body, headers: {
      "Content-Type" => "application/json",
      "X-Slack-Request-Timestamp" => timestamp.to_s,
      "X-Slack-Signature" => signature
    }
  end

  def mention_event(text, ts:)
    { type: "event_callback",
      event: { type: "app_mention", text: text, channel: "C42", ts: ts, user: "U7", team: "T1" } }
  end
end
