# Authoring an agent

This guide describes every file you write for a xeno agent, for the person or the coding agent
writing them. It states the rules the code enforces, with an example for each part. For the
first run of an app, start with [getting started](getting-started.md).

After any change under `agent/`, run `xeno info` (`bin/rails xeno:info` in a Rails app). It
prints the resolved agent and lists problems under Diagnostics: a misnamed file, a tool that
does not subclass `Xeno::Tool`, a connection with no description. These are reported, not
raised, so the rest of the agent still loads.

## The agent/ directory

An agent is the `agent/` directory at the app root. Each path has one meaning, and the path
supplies every name: there are no `name:` fields.

```text
agent/
├── agent.rb             # optional: the model, token limits, RubyLLM and xeno settings
├── instructions.md      # the system prompt
├── instructions.rb      # optional: more of the system prompt, built per turn
├── tools/
│   └── charge_card.rb   # the tool "charge_card": class Xeno::Tools::ChargeCard
├── connections/
│   └── linear.rb        # the connection "linear": Xeno.connection :linear
├── skills/
│   └── invoices/
│       ├── SKILL.md     # the skill "invoices": instructions the model loads on demand
│       └── references/
│           └── tax_rules.md
├── memory/
│   └── preferences.rb   # the memory slot "preferences": Xeno.memory
├── channels/
│   └── slack.rb         # the Slack channel: Xeno.channel :slack
├── schedules/
│   └── weekly_recap.md  # the schedule "weekly_recap"
├── hooks/
│   └── metrics.rb       # event handlers: Xeno.hook "turn.settled"
└── lib/
    └── pricing.rb       # plain Ruby your files require themselves
```

Naming rules:

- Tool, connection and schedule file names are snake_case: a lowercase letter, then lowercase
  letters, digits and underscores.
- `tools/charge_card.rb` must define `Xeno::Tools::ChargeCard`, a subclass of `Xeno::Tool`. The
  model calls the tool by the file name, `charge_card`.
- `connections/linear.rb` must call `Xeno.connection :linear`, with the same name as the file.
- `memory/preferences.rb` is the memory slot "preferences": it calls `Xeno.memory`, and the file
  name is the slot's name, snake_case and up to 40 characters.
- `skills/invoices/SKILL.md` is the skill "invoices". The `name:` in its front matter must match
  the folder.
- `ask_question`, `connection_search`, `connection_call` and `load_skill` are built-in tool names. A tool
  file may not use them, and may not start with a connection's or a memory slot's name followed
  by `__`. A slot and a connection cannot share a name.
- Ruby files at the top of `agent/`, other than `agent.rb` and `instructions.rb`, are not
  loaded, and `xeno info` warns about them.
- `agent/lib/` is not loaded for you. Require its files from the files that use them:
  `require_relative "../lib/pricing"`.

In a Rails app, the agent's tools can use the app's models, jobs and credentials directly.

## agent.rb

```ruby
RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }

Xeno.agent do
  model "claude-sonnet-4-6"
  limits input_tokens: 2_000_000, output_tokens: 200_000
end
```

- `model "id"` takes any RubyLLM model id. Its options are `provider:`, `assume_model_exists:`
  and `protocol:`; xeno ignores any other option. With no `model` line, the agent uses
  RubyLLM's default model.
- `assume_model_exists: true` skips the model registry, for ids it does not know. Automatic
  compaction then needs `config.compaction_context_window`.
- `limits` caps the tokens one session may use, per axis; `false` turns an axis off. Once a
  session has used more than a cap, its next model call fails the turn, with a
  `budget.exceeded` event.
- `RubyLLM.configure` sets provider keys. In a Rails app it can live in an initializer instead.
- A standalone app also calls `Xeno.configure` here. A Rails app does that in
  `config/initializers/xeno.rb`. [configuration.md](configuration.md) lists every setting.

## Instructions

`instructions.md` is the system prompt, sent with every model call. `instructions.rb` adds to
it per turn:

```ruby
# agent/instructions.rb
Xeno.instructions do |context|
  name = context.principal&.dig("name")
  "You are helping #{name || "a guest"}. Today is #{Date.current}."
end
```

- The block gets `context.session` and `context.principal`, the principal the turn runs as
  (see [Principals](#principals)).
- Its return value is appended to `instructions.md`, after a blank line. Either file alone is
  enough.
- It runs each time a turn is staged, so keep it fast. If it raises, xeno logs a warning and
  the turn uses `instructions.md` alone.
- Changes reach the next turn once the app reloads the agent. In development, an edit to a
  Ruby file under `agent/` or to `instructions.md` does that.

## Tools

A tool is a class in `agent/tools/`. The model reads its description and parameters, decides
when to call it, and reads what `execute` returns.

```ruby
# agent/tools/refund_order.rb
class Xeno::Tools::RefundOrder < Xeno::Tool
  description "Refund an order in full. Irreversible."
  parameter :order_id, type: :integer, description: "The order to refund"
  parameter :reason, description: "Why, in a few words", required: false

  approval :always

  def self.label(arguments)
    "Refund order ##{arguments[:order_id]}"
  end

  def execute(order_id:, reason: nil)
    order = Order.find_by(id: order_id, account_id: principal&.dig("account_id"))
    return { error: "No order #{order_id} on this account." } unless order

    refund = order.refund!(reason: reason, idempotency_key: "refund-#{order.id}")
    { refunded: order.id, refund_id: refund.id }
  end
end
```

### Parameters

- `parameter :name, type:, description:, required:`. `type:` is `:string` (the default),
  `:integer`, `:number`, `:boolean`, `:array` or `:object`. `required:` defaults to `true`.
- The model sends JSON, so xeno casts each argument to its declared type before `execute` runs:
  `"4200"` becomes `4200` for an `:integer`. An argument it cannot cast is not passed on: the
  model gets an error result naming the parameter, and `execute` does not run.
- With no `parameter` lines, the parameters come from `execute`'s keyword arguments, as strings.
  For nested structures, RubyLLM's `parameters do ... end` schema block works too; arguments
  declared that way are passed as the model sent them.
- No parameter may be named `tool_call`. Declare `tool_call:` on `execute` instead to receive
  the call itself, a `RubyLLM::ToolCall`, whose `id` is useful in logs.

### Inside execute

- `principal` is who the call runs for: the sender of the message that started the turn. Scope
  every query to it, as `Order.find_by(... account_id: ...)` does above.
- `session` is the `Xeno::Session` the call runs in, and `state` is its key-value store (see
  [Memory](#memory)).
- Return a String, or a Hash or an Array, which reaches the model as JSON.
- An exception becomes an error result the model reads, `{"error":"refund_order raised
  ActiveRecord::RecordInvalid: ..."}`. The call ends `failed` and is not retried.
- A result longer than `config.max_tool_result_bytes` (100 KB by default) is cut, and ends with
  a note the model reads.
- A tool body may run as long as it needs. A background heartbeat keeps the turn's claim alive
  meanwhile.

### At most once

xeno marks a call as started just before `execute` runs. If the process dies after that, the
call never runs again. The model reads that its outcome is unknown and should check before
repeating it. So a tool with a side effect should be easy to check or safe to repeat: pass an
idempotency key to the service it calls, as `refund!` does above, or look for the record it
would create.

### Approval cards

When a call waits for approval, the card shows `label(arguments)` as its first line and
`preview(arguments)` as a block of text under it. `arguments` has indifferent access. Both are
optional; by default the card shows the tool name and the raw arguments, and the arguments stay
the record of what was approved. Cards show both as plain text, so markup shows as written.

## Approvals

`approval` decides whether a call runs at once, waits for a person, or is denied.

| Policy | What happens |
|---|---|
| `:never` (the default) | The call runs. |
| `:always` | Every call waits for a person. |
| `:once` | Calls wait until someone approves one. Then later calls to the same tool run without asking, for the rest of the session, whatever their arguments. A later denial makes the next call ask again. |
| a lambda | Called with an `ApprovalContext`. `:approve` runs the call, `:deny` denies it with no person involved, any other truthy value makes it wait, and a falsy value runs it. |

```ruby
approval ->(ctx) do
  amount = ctx.arguments["amount_cents"].to_i
  if amount <= 500 then :approve
  elsif amount > 100_000 then :deny
  else true # ask a person
  end
end
```

The `ApprovalContext` has `session`, `turn`, `tool_name`, `arguments` (as the model sent them),
and `principal`, the requester. A tool that declares RubyLLM's `requires_approval` and no xeno
`approval` waits for a person, as `:always` does.

### Who may answer

By default only the requester may approve or deny a call: the principal whose message started
the turn. `approvers` replaces that rule. With it, the lambda alone decides who may answer:

```ruby
approvers ->(ctx) { ctx.responder&.dig("role") == "finance" }
```

The lambda gets the same `ApprovalContext`, with `responder` set to whoever is answering and
`principal` set to the requester. It runs for approvals and denials alike, and a lambda that
raises refuses. The requester may answer only if the lambda allows them, so this is how to say
"someone else must approve":

```ruby
approvers ->(ctx) { ctx.responder != ctx.principal && ctx.responder&.dig("role") == "ops" }
```

To let the requester answer as well as others, include them in the lambda. A turn with no
principal takes an answer from anyone. Questions take an answer from anyone.

### Questions

The built-in `ask_question` tool lets the model ask a person something and wait. It takes
`question` and optional `choices`. Nothing to declare: every agent has it.

### Answers

A waiting call parks the turn: no process waits, and the request is a database row. It can
wait for days. An answer can come from:

- the dev UI's buttons, or Slack's;
- `POST /agent/v1/sessions/:id/inputs` with `{"action_id": 12, "decision": "approve"}`, or
  `"deny"` with an optional `"reason"`, or `{"action_id": 13, "answer": "Tuesday"}` for a
  question;
- a message on any channel, which answers the oldest open request when it fits: **approve**
  or **1**, **deny** or **2** (any case) for an approval, from someone who may answer it; a
  choice's number or label for a question with choices; any text for a question without them.
  Any other message from the requester withdraws the open requests, and the model reads that
  message in the same turn;
- code: `Xeno::Inputs.approve!(action, principal:)`, `Xeno::Inputs.deny!(action, reason:,
  principal:)`, `Xeno::Inputs.answer!(action, "Tuesday", principal:)`.

When every waiting call of the turn is answered, the turn resumes. An approved call runs. A
denied one does not, and the model reads `{"denied":true,"reason":"denied by user"}` (or the
reason given). A question's answer reaches the model as `{"answer":"Tuesday"}`. Over HTTP,
an answer to a call that no longer waits gets 409, and one in a session that was reset gets
410.

Schedule runs have no one to ask: a call that would wait fails the run instead.

## Principals

A principal is whoever a message comes from, as a JSON object:

- over HTTP, what your `config.authenticate` lambda returns, for example
  `{ "user_id" => 42, "account_id" => 7 }`;
- on Slack, `{ "type" => "slack", "user_id" => "U…", "team_id" => "T…", "channel_id" => "C…" }`;
- in the dev UI, and for the dev API when `config.authenticate` is not set, `{ "user" => "dev" }`;
- for a schedule, `{ "type" => "app", "schedule" => "weekly_recap" }`.

A session belongs to the principal that opened it. Every HTTP endpoint for the session answers
404 to anyone else, apart from the answers an `approvers` policy allows. Each turn runs as the
principal whose message started it: tools read it as `principal`, approval lambdas as
`ctx.principal`, dynamic instructions as `context.principal`. Over HTTP that is always the
session's owner. In a shared Slack thread, it is whoever posted.

## Connections

A connection lets the agent use the tools of a remote MCP server:

```ruby
# agent/connections/linear.rb
Xeno.connection :linear do
  description "Linear workspace: issues, projects, cycles, and comments."
  transport :http, url: "https://mcp.linear.app/mcp"
  headers { { "Authorization" => "Bearer #{ENV.fetch('LINEAR_TOKEN')}" } }
  allow %w[search_issues get_issue create_comment]
  approval :once
end
```

The model finds remote tools with the built-in `connection_search` tool and runs them with
`connection_call`, as `linear__search_issues`. A connection's `approval` defaults to
`:always`, and `approvers` works as for tools. [connections.md](connections.md) covers
transports, timeouts, auth and errors.

## Skills

A skill is a folder of instructions the model reads only when a task needs them, in the open
[Agent Skills](https://agentskills.io/specification) format, so skills written for other tools
work here:

```markdown
---
name: invoices
description: Bills an order as a PDF. Use when someone asks for an invoice or a bill.
---
Read references/tax_rules.md for the customer's country, then bill the order.
```

- The folder name is the skill's name. The front matter needs `name` (lowercase letters, digits
  and single hyphens, the same as the folder) and `description` (up to 1,024 characters). The
  other fields in the format are read and ignored.
- The system prompt lists each skill's name and description on every turn. Write the description
  as what the skill does and the requests that should trigger it: it decides whether the model
  ever loads the skill.
- The model loads a skill with the built-in `load_skill` tool, which returns the instructions
  without the front matter. Given a `file`, a path inside the skill's folder, it returns that
  file instead, as `references/tax_rules.md` above. Keep `SKILL.md` short and move long material
  into files like that.
- Reads stay inside the skill's folder: absolute paths, `..` and links that lead out are refused.
  Only text files are returned.
- Loading is never gated by approval, and a skill never adds tools. Skills are instructions and
  files only: xeno does not run a skill's scripts, so do not ship any for the model to run.
- A load is an ordinary tool call: it has a `call.settled` event, runs at most once, and its
  result is cut at `config.max_tool_result_bytes`.

`xeno info` lists the skills and reports a folder with no `SKILL.md`, a name that differs from
the folder, and a missing or empty description. A skill with a problem is left out; the rest
still load.

## Schedules

A schedule is a markdown file whose front matter holds a `cron:` line and whose body is the
message the run starts with:

```markdown
---
cron: "0 9 * * 1"
---
Summarize the week's activity and post the highlights.
```

- The file name is the schedule's name: `schedules/weekly_recap.md` is `weekly_recap`.
- Each run is a new session that runs as `{ "type" => "app", "schedule" => "weekly_recap" }`.
- A run cannot wait for a person, so a call that needs approval fails the run.
- By default the run's answer stays in its session. `deliver_to:` also posts the final answer to a
  channel: see below.
- The schedule fires through Solid Queue's recurring tasks. A standalone app writes them at
  boot. A Rails app writes them to `config/recurring.yml` with `bin/rails xeno:schedules:sync`,
  run again after each change.
- Development never fires on the clock. Trigger a run by name with
  `POST /agent/v1/dev/schedules/weekly_recap`.

### Delivering the answer to a channel

Add `deliver_to:` to the front matter, as the channel's name and a target joined by a colon:

```markdown
---
cron: "0 8 * * 1"
deliver_to: "slack:C0123ABC"
---
Write the weekly digest of orders and refunds.
```

When the run completes, its final answer is posted to that Slack channel (or DM) id as a new
message, with the bot token of the `agent/channels/slack.rb` channel. The run still has no one to
answer it, so a call that needs approval still fails the run. A run that fails posts
nothing, and a post that fails is logged and does not fail the run. `xeno info` reports a
`deliver_to` that is malformed (the schedule is left out) or names a channel the agent does not
declare. A schedule without `deliver_to` behaves as before.

## Hooks and events

Everything a session does is written as an event: append-only rows with an index per session.
A hook runs your code after an event is written:

```ruby
# agent/hooks/metrics.rb
Xeno.hook "turn.settled" do |event|
  Metrics.increment("agent.turns", tags: [ event.data["outcome"] ])
end

Xeno.hook "*" do |event|
  Rails.logger.info("xeno #{event.event_type} #{event.data}")
end
```

- The handler gets the event: `event_type`, `data` (a Hash with string keys), `index` and
  `session`.
- Hooks observe; they cannot change what happens. A hook that raises is logged and skipped.
- They run at least once per event, and a replayed step writes new events. Key side effects on
  `(turn_id, step)` from the data, or on `(session_id, index)`.
- A hook on a name nothing emits never runs. `xeno info` lists it, and a warning is logged when
  the agent loads.

The event names:

```text
session.started session.ended
message.received message.completed reasoning.completed
turn.started turn.paused turn.settled
model.started model.settled usage.recorded
call.requested call.started call.settled
interaction.opened interaction.settled
connection.searched
context.started context.settled
budget.exceeded
```

Each item that runs and ends, a turn, a model call, a tool call, an interaction (an approval or
a question) and a compaction, ends with one `*.settled` event whose `outcome` says how. New
outcomes may appear later, so keep a default branch. [runtime.md](runtime.md#events) lists
each event's data.

## Channels

HTTP is built in. Slack is declared in `agent/channels/slack.rb`:

```ruby
Xeno.channel :slack do
  signing_secret ENV["SLACK_SIGNING_SECRET"]
  bot_token     ENV["SLACK_BOT_TOKEN"]
  thread_replies true # optional: replies in the agent's threads need no mention
  stream_replies true # optional: post the reply, then edit it as it arrives
end
```

The [README](../README.md#slack) covers the Slack app's scopes, events and URLs.

## Memory

Memory is what the agent still knows in a later conversation. A session's `state` is working
memory for one conversation; a memory slot is for everything that should outlive it.

### Working memory: session state

```ruby
def execute(city:)
  searches = state.get("searches").to_i + 1
  state.update("searches" => searches, "last_city" => city)
  # ...
end
```

- `get` (or `[]`), `set` (or `[]=`), `update` (merges, under a row lock), `delete` and `to_h`.
- Values are JSON: symbols become strings, and a value JSON cannot hold raises `Xeno::Error`
  before anything is written.
- Reads go to the database, so a tool in another worker sees the last write. State survives
  restarts, is never shared between sessions, and `reset` clears it.

### Long-term memory: a slot

A slot is one file under `agent/memory/`, and the file name is the slot's name:

```ruby
# agent/memory/preferences.rb
Xeno.memory do
  description "Standing preferences about how this person likes to work."
  scope :principal
end
```

- `scope` (required) decides who shares the slot's records:
  - `:principal` is the person the turn runs as. In a shared Slack thread, each person reads and
    writes their own records, and a person's records follow them from channel to channel. A turn
    without a principal (an `authenticate` lambda that returns `true`) has no access to the slot:
    it gets no tools and no records.
  - `:session` is one session's records, removed when the session is destroyed.
  - `:agent` is one set of records for every session of the agent.
- `description` tells the model what belongs in the slot. It is part of every tool's description
  and of the recalled text, so write it for the model.
- `recall_limit` is the most bytes of records shown to the model before each call (default
  4000). It is also the most one record can take; a longer one is refused when saved.
- `approval` gates saving and forgetting, as for a tool (`:never` is the default, so the model
  saves without asking). `approvers` says who may answer, as for a tool. Searching never
  asks.

The records are rows of `xeno_memories` in the app's own database, so they survive deploys and
need no other service. A record has a key and some content; saving under a key that already
exists replaces that record's content. xeno keeps no earlier versions.

The model reads and writes a slot with three tools, named after it:

| Tool | What it does |
|---|---|
| `preferences__remember(key, content)` | Saves a record, replacing the one with that key. |
| `preferences__forget(key)` | Removes a record. |
| `preferences__search(query)` | Finds records by a word in the key or the content; without a query, lists the newest, up to 50. |

They are ordinary calls: they run through the runner with an action row, never run twice, end in
`call.settled`, and their results are cut at `config.max_tool_result_bytes`.

Before each model call, the slot's records for the turn's scope are shown to the model as a
user message, labelled as recalled data, just before the latest user message. It is never written
to the transcript, so compaction cannot summarize the records away and the history never repeats
them, and it is not part of the system prompt, so a record cannot speak with the prompt's
authority and a change to a record leaves the prompt's cache alone. The newest records come
first, up to `recall_limit` bytes, and the model is told how many older ones were left out and
that `preferences__search` reads them. A record saved during a turn is shown from the next model
call. The records are text a user wrote: tell the agent in `instructions.md` what is worth saving
and what is not.

```markdown
Memory holds notes people asked you to keep. Save only lasting preferences and facts that will
help in later conversations, and tell the person when you save or forget something. Never save
passwords, access tokens, payment details or one-time codes.
```

`xeno info` lists each slot with its scope and how many records it holds, and reports a slot
without a valid scope. A slot with a problem is left out; the rest still load.

A slot suits notes the model writes and reads in its own words. When the facts already live in
your own models, such as orders or a customer's plan, keep them there: give the agent a tool that
queries them, scoped to `principal`, or read them in `instructions.rb`. A slot is the better
fit for what only the conversations know.

## Testing

`require "xeno/test_helper"` adds a scripted fake model and assertions for the park and resume
arc. Tests run offline. [testing.md](testing.md) has the setup for both kinds of app; in short:

```ruby
# test/agent/memory_test.rb
require "test_helper"

class MemoryTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "a preference saved in one session is recalled in the next, for the same person only" do
    start_fake_llm do |body|
      if Xeno::FakeLLM.tool_result_in_current_turn?(body)
        Xeno::FakeLLM.text("Noted.")
      elsif Xeno::FakeLLM.last_user_content(body).start_with?("Remember")
        Xeno::FakeLLM.tool_call("preferences__remember", { key: "seat", content: "Prefers window seats" })
      else
        recalled = body["messages"].map { |message| message["content"].to_s }.grep(/Recalled memory "preferences"/)
        Xeno::FakeLLM.text(recalled.join)
      end
    end
    ada = { "user" => "ada" }

    perform_enqueued_jobs { Xeno::Session.start!(message: "Remember that I prefer window seats", principal: ada) }

    later = nil
    perform_enqueued_jobs { later = Xeno::Session.start!(message: "What do you know about me?", principal: ada) }
    assert_includes agent_reply(later), "Prefers window seats"

    other = nil
    perform_enqueued_jobs do
      other = Xeno::Session.start!(message: "What do you know about me?", principal: { "user" => "grace" })
    end
    assert_not_includes agent_reply(other), "Prefers window seats"
  end
end
```

- `start_fake_llm { |body| ... }` answers each model request with what the block returns:
  `Xeno::FakeLLM.text("...")` or `Xeno::FakeLLM.tool_call("name", { ... })`. The block reads
  the request with `tool_result?`, `tool_result_in_current_turn?`, `last_user_content` and
  `well_formed_tool_calls?`.
- `Xeno::Session.start!(message:, principal:)` opens a session as a channel would.
- `assert_parked(session, tool: "charge_card")` returns the waiting action; answer it with
  `Xeno::Inputs.approve!(action, principal:)`.
- `agent_reply(session)` is the latest reply, and `assert_turn_finished(session)` checks how
  the last turn ended.
