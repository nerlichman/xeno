# Testing your agent

xeno ships the same test engine its own suite runs on: a scripted fake model
(`Xeno::FakeLLM`), a fake Slack (`Xeno::FakeSlack`) and assertion helpers for the park/resume arc
(`Xeno::TestHelper`). Your agent tests run offline and cost nothing. The fake lives in
a thread inside the test process, so even kill-and-resume scenarios work.

## Setup

`Xeno::FakeLLM` is a small HTTP server built on `webrick`, which your app's bundle does not
include. Add it to the Gemfile (in a Rails app, to the test group) and run `bundle install`.

In a Rails app, add this to `test/test_helper.rb`, after the lines it already has:

```ruby
require "xeno/test_helper"

class ActiveSupport::TestCase
  include Xeno::TestHelper
end
```

`bin/rails test` runs the tests.

A standalone app has no test setup of its own. Create `test/test_helper.rb`:

```ruby
ENV["RAILS_ENV"] = "test"
ENV["XENO_SKIP_MODEL_REFRESH"] = "1" # tests never fetch the model registry
require "xeno/standalone"
Xeno.rails_app
ActiveJob::Base.queue_adapter = :test

require "rails/test_help"
require "xeno/test_helper"

class ActiveSupport::TestCase
  include Xeno::TestHelper
end
```

The test database is `storage/xeno_test.sqlite3`, migrated when the helper loads. Run one file,
or every test under `test/`:

```bash
bundle exec ruby -Itest test/agent/charge_card_test.rb
bundle exec ruby -Itest -e 'Dir["./test/**/*_test.rb"].each { |file| require file }'
```

Point the agent at the fake model in tests. The fake speaks the Chat Completions
dialect through RubyLLM's keyless Ollama provider, so the test branch in
`agent/agent.rb` is:

```ruby
Xeno.agent do
  if Rails.env.test?
    model "fake-model", provider: :ollama, assume_model_exists: true
  else
    model "claude-sonnet-4-6"
  end
end
```

`start_fake_llm` wires `RubyLLM.configure { |c| c.ollama_api_base = ... }` for you, then
stops the server after each test and puts the api base back the way it was.

## A worked example

The `charge_card` tool from the [getting-started guide](getting-started.md), tested end to end: the
model decides to charge, the turn parks for approval, a human approves, the tool runs once.

```ruby
# test/agent/charge_card_test.rb
require "test_helper"

class ChargeCardTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "charging parks for approval and runs once when approved" do
    start_fake_llm do |body|
      if Xeno::FakeLLM.tool_result?(body)
        Xeno::FakeLLM.text("Done: charged $42.")
      else
        Xeno::FakeLLM.tool_call("charge_card", { amount_cents: 4200 })
      end
    end

    session = nil
    perform_enqueued_jobs do
      session = Xeno::Session.start!(message: "charge me $42",
                                     principal: { "user" => "test" })
    end

    # Parked: the approval is a database row, no process is waiting.
    action = assert_parked(session, tool: "charge_card")
    assert_equal({ "amount_cents" => 4200 }, action.input)
    assert_nil agent_reply(session)

    # Approve and let the resume job run.
    perform_enqueued_jobs do
      Xeno::Inputs.approve!(action, principal: { "user" => "test" })
    end

    assert_turn_finished(session)
    assert_equal "Done: charged $42.", agent_reply(session)
  end
end
```

The script block sees every request body the model would: use the predicates
(`tool_result?`, `tool_result_count`, `tool_result_in_current_turn?`,
`last_user_content`, `well_formed_tool_calls?`) to branch, and return either
`Xeno::FakeLLM.text(...)`, `Xeno::FakeLLM.tool_call(...)`, or a full Chat Completions
envelope when you need one. `fake.requests` records every parsed body for assertions,
including that attachments actually reached the provider payload.

## The helpers

- `start_fake_llm { |body| ... }`: boots the fake, wires RubyLLM, cleans up after the
  test. Returns the fake.
- `assert_parked(session, tool: nil)`: asserts the session is waiting and returns the
  pending action. For connection calls, `tool:` is the qualified
  `<connection>__<tool>` name.
- `agent_reply(session)`: the agent's latest text reply, `nil` before any.
- `assert_turn_finished(session, status: "completed")`: the latest turn's terminal
  state.

Denials and questions go through the same door: `Xeno::Inputs.deny!(action, principal: ...)`
and `Xeno::Inputs.answer!(action, "tuesday")` resolve a parked action exactly the way
production channels do. Approvals and denials must come from the principal of the turn that
asked (or, when the tool has an `approvers` policy, one it allows): the principal the session started with, or the
one a follow-up message was sent with (`receive_message!(text, principal: ...)`).

## Testing a Slack channel

`Xeno::FakeSlack` stands in for Slack's Web API, so your Slack channel runs offline: signed
events go in, and the messages and approval cards the agent posts come out. Like the fake model
it is a small `webrick` server in a thread of the test process. Point the channel at it with
`api_base`, then post events signed with the same secret the channel verifies with:

```ruby
class SlackChannelTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include Xeno::TestHelper

  setup do
    Xeno.definition # load the agent first, so its own channel file does not replace this channel
    @slack = Xeno::FakeSlack.new.start
    @channel = Xeno.channel(:slack) do
      signing_secret "test-secret"
      bot_token "xoxb-test"
    end
    @channel.api_base(@slack.url)
  end

  teardown { @slack.stop }

  test "a mention gets a reply in its thread" do
    start_fake_llm { Xeno::FakeLLM.text("Order shipped.") }
    event = { type: "event_callback",
              event: { type: "app_mention", text: "<@UBOT> where is ORD-1?", channel: "C42",
                       ts: "1000.1", user: "U7", team: "T1" } }

    perform_enqueued_jobs do
      post "/agent/v1/channels/slack/events", **Xeno::FakeSlack.signed_event(event, secret: "test-secret")
    end

    reply = @slack.posts.sole
    assert_equal "C42", reply["channel"]
    assert_equal "1000.1", reply["thread_ts"]
    assert_equal "Order shipped.", reply["text"]
  end
end
```

`Xeno::FakeSlack.signed_event` and `signed_interaction` return the body and headers of a
correctly signed request, for a button click use `signed_interaction` with a `block_actions`
payload whose `response_url` is `"#{@slack.url}/response_url"`. They take `secret:` and an
optional `timestamp:`, so a wrong secret or an old timestamp tests the refusal. The fake records:

- `posts`: each `chat.postMessage` call (`"channel"`, `"thread_ts"`, `"text"`, `"blocks"`, plus
  the `"authorization"` header and the `"ts"` it answered with). An approval card is a post with
  `"blocks"`.
- `updates`: each `chat.update` call. Script `update_responses` with `[ :rate_limited ]` to
  answer the next one with a 429.
- `interaction_responses`: what the channel answered to a click's `response_url`.
- `file_downloads`: the `Authorization` header of each download of
  `"#{@slack.url}/files/pixel.png"`, for attachment tests.

`webrick` must be in your Gemfile's test group, as for the fake model. Stop the fake in
teardown, and remove the channel you registered if other tests share the process
(`Xeno::Channels.registry.delete(:slack)`).

## Testing durability itself

You usually don't need to: the gem's suite already proves the park → kill -9 →
resume arc, but the pieces are public: park with a gated tool, run the resume with a
fresh `perform_enqueued_jobs` (or a new process; the fake survives killed workers),
and assert your tool's side effect happened exactly once. Scripted usage
(`Xeno::FakeLLM.text("hi", usage: { prompt: 9000, completion: 100 })`) drives budget
and compaction behavior deterministically.

## Trying the agent without a model key

The fake model also runs outside tests, so you can click through the dev UI before you have a
provider key. With `webrick` in the Gemfile (in a Rails app, outside the test group), save this as
`fake_model.rb` in the app root:

```ruby
require "xeno/test_helper/fake_llm"

fake = Xeno::FakeLLM.new(port: 4000) do |body|
  said = Xeno::FakeLLM.last_user_content(body).to_s
  if Xeno::FakeLLM.tool_result_in_current_turn?(body)
    Xeno::FakeLLM.text("Done: #{body["messages"].last["content"]}")
  elsif said.match?(/charge/i)
    Xeno::FakeLLM.tool_call("charge_card", { amount_cents: 4200 })
  else
    Xeno::FakeLLM.text("You said: #{said}")
  end
end

fake.start
puts "fake model listening on #{fake.url}"
sleep
```

Point `agent/agent.rb` at it:

```ruby
RubyLLM.configure { |c| c.ollama_api_base = "http://127.0.0.1:4000" }

Xeno.agent do
  model "fake-model", provider: :ollama, assume_model_exists: true
end
```

Run `bundle exec ruby fake_model.rb` in one terminal and the app (`xeno server`, or
`bin/rails server`) in another. Put the real model back in `agent/agent.rb` when you have a key.
