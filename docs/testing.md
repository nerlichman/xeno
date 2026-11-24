# Testing your agent

xeno ships the same test engine its own suite runs on: a scripted fake model
(`Xeno::FakeLLM`) and assertion helpers for the park/resume arc
(`Xeno::TestHelper`). Your agent tests run fully offline — zero cost, zero flake,
and the fake lives in a thread inside the test process, so even kill-and-resume
scenarios work.

## Setup

Add `webrick` to your Gemfile's test group (the fake is a tiny HTTP server), then in
`test/test_helper.rb`:

```ruby
require "xeno/test_helper"

class ActiveSupport::TestCase
  include Xeno::TestHelper
end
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

The scaffold's gated tool, tested end to end — the model decides to charge, the turn
parks for approval, a human approves, the tool runs exactly once:

```ruby
# test/agent/charge_card_test.rb
require "test_helper"

class ChargeCardTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "charging parks for approval and runs once when approved" do
    start_fake_llm do |body|
      if Xeno::FakeLLM.tool_result?(body)
        Xeno::FakeLLM.text("Done — charged $42.")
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
    assert_equal "Done — charged $42.", agent_reply(session)
  end
end
```

The script block sees every request body the model would: use the predicates
(`tool_result?`, `tool_result_count`, `tool_result_in_current_turn?`,
`last_user_content`, `well_formed_tool_calls?`) to branch, and return either
`Xeno::FakeLLM.text(...)`, `Xeno::FakeLLM.tool_call(...)`, or a full Chat Completions
envelope when you need one. `fake.requests` records every parsed body for assertions
— including that attachments actually reached the provider payload.

## The helpers

- `start_fake_llm { |body| ... }` — boots the fake, wires RubyLLM, cleans up after the
  test. Returns the fake.
- `assert_parked(session, tool: nil)` — asserts the session is waiting and returns the
  pending action. For connection calls, `tool:` is the qualified
  `<connection>__<tool>` name.
- `agent_reply(session)` — the agent's latest text reply, `nil` before any.
- `assert_turn_finished(session, status: "completed")` — the latest turn's terminal
  state.

Denials and questions go through the same door: `Xeno::Inputs.deny!(action, principal: ...)`
and `Xeno::Inputs.answer!(action, "tuesday")` resolve a parked action exactly the way
production channels do. Approvals and denials must come from the principal of the turn that
asked (or one an `approvers` policy allows): the principal the session started with, or the
one a follow-up message was sent with (`receive_message!(text, principal: ...)`).

## Testing durability itself

You usually don't need to — the gem's suite already proves the park → kill -9 →
resume arc — but the pieces are public: park with a gated tool, run the resume with a
fresh `perform_enqueued_jobs` (or a new process; the fake survives killed workers),
and assert your tool's side effect happened exactly once. Scripted usage
(`Xeno::FakeLLM.text("hi", usage: { prompt: 9000, completion: 100 })`) drives budget
and compaction behavior deterministically.
