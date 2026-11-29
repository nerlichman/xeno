# xeno

xeno is a framework for durable AI agents. Built on Rails, it runs standalone (`xeno new my-agent`) or inside the Rails app you already have.

A xeno agent is a session that survives restarts and deploys mid-turn, waits days for a human approval without holding a process, and resumes exactly where it stopped. Under the hood, xeno composes [RubyLLM](https://rubyllm.com) for model calls with ActiveJob and ActiveRecord for durability.

xeno requires Ruby 3.2 or newer, Rails 8.1.4.1 or newer, and RubyLLM 2.2 (`ruby_llm >= 2.2.3, < 2.3`).

## The filesystem is the authoring interface

A xeno agent is a directory:

```text
agent/
├── agent.rb            # optional: model and runtime config
├── instructions.md     # the always-on system prompt
├── instructions.rb     # optional: dynamic instructions, resolved per turn
├── tools/
│   └── get_weather.rb  # tool "get_weather" (class Xeno::Tools::GetWeather)
├── connections/
│   └── linear.rb       # a remote MCP server the agent can search and call
├── skills/
│   └── invoices/
│       └── SKILL.md    # instructions the model loads on demand
├── memory/
│   └── preferences.rb  # a memory slot: records kept across conversations
├── channels/
│   └── slack.rb        # Slack; HTTP is built in
├── hooks/
│   └── metrics.rb      # observe-only event handlers
└── schedules/
    └── weekly_recap.md # cron-triggered agent session
```

The path supplies the name; there are no `name:` fields. `xeno info` prints the resolved agent and flags anything misplaced.

[docs/authoring.md](docs/authoring.md) describes each of these files, for you or a coding agent: tools, approvals, connections, skills, schedules, hooks, memory and tests.

## Quick start

[docs/getting-started.md](docs/getting-started.md) walks through both setups step by step: a first message, a tool that asks for approval, and Slack.

Standalone, from nothing:

```bash
gem install xeno
xeno new my-agent && cd my-agent
bundle install
echo 'ANTHROPIC_API_KEY=your-key' >> .env   # your model provider's key
xeno server
```

Before `xeno server`, uncomment the two lines in `agent/agent.rb` that pass the key to RubyLLM and pick a model:

```ruby
RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }

Xeno.agent do
  model "claude-sonnet-4-6"
end
```

Any RubyLLM provider works the same way. With no `model` line the agent uses RubyLLM's default model, which runs on OpenAI and needs `OPENAI_API_KEY`. Until the key is set, `xeno info` warns and a message is answered with these steps instead of a reply.

One process: web and jobs in the same Puma, SQLite, no external services. The dev chat UI is at `http://localhost:3000/agent/dev`.

In an existing Rails app:

```bash
bundle add xeno
bin/rails g xeno:install
bin/rails db:migrate
```

The generator creates `agent/` at your app root and mounts the engine at `/agent`. It also copies ActiveStorage's migrations, since RubyLLM keeps message attachments there and loads them with every transcript. Tools are your domain code: they call your models, policies, and credentials directly, with no connector layer in between.

Give RubyLLM your provider's key the same way, in `agent/agent.rb` or an initializer, reading it from the environment or `Rails.application.credentials`:

```ruby
RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }
```

## A minimal example

Add a gated tool at `agent/tools/charge_card.rb`:

```ruby
class Xeno::Tools::ChargeCard < Xeno::Tool
  description "Charge the customer's card. Irreversible."
  parameter :amount_cents, type: :integer, description: "Amount in cents"

  approval :always

  def execute(amount_cents:)
    PaymentService.charge!(amount_cents)
  end
end
```

Send "charge $42 to my card" and the agent decides to call the tool. `approval :always` parks the turn: the job ends, and the pending approval is a database row. Kill the process, deploy, come back tomorrow. When you approve (over HTTP, or one click in the dev UI), the turn resumes from its last checkpoint and the tool runs exactly once.

Approval cards show the tool name and raw arguments by default. A tool can say what a call means instead by defining `self.label(arguments)` (one line) and `self.preview(arguments)` (a short block of text shown under the label, as written). Both are advisory: the arguments stay the record of what was approved.

That arc is an end-to-end test (`test/demo_acceptance_test.rb`, three real processes) and a watchable script (`script/demo.sh`).

## How durability works

Work nests session → turn → step. A turn is one ActiveJob; a step is one model call plus its tool calls, checkpointed in your database:

- A tool call is marked as started just before its body runs, and its result commits together with the transcript write. A killed process resumes from the last checkpoint: recorded calls replay without running, and a call that had started never runs again. The model reads that its outcome is unknown and checks before repeating it.
- Turn claims use an atomic compare-and-swap with heartbeats, stale-claim takeover, fencing tokens, and a reaper for orphaned turns. Any ActiveJob backend works; with Solid Queue the whole story is database rows.
- Parking ends the job. A parked session costs nothing for days; resolving its pending input enqueues the resume.
- A message from the person a turn runs for joins that turn at its next model call, so the agent reads it without starting over. Anyone else's message waits for the turn to end and becomes a turn of its own.

`docs/runtime.md`, shipped inside the gem, documents the runtime invariants in full.

## Sessions over HTTP

The engine mounts at `/agent`:

```text
POST /agent/v1/sessions                    create a session          → { session_id, continuation_token }
POST /agent/v1/sessions/:id/messages       follow-up message         (joins the active turn; steer: false waits)
POST /agent/v1/sessions/:id/inputs         approve / deny / answer   (by action_id)
POST /agent/v1/sessions/:id/cancel         stop the active turn
POST /agent/v1/sessions/:id/compact        summarize old history
POST /agent/v1/sessions/:id/reset          retire the session
GET  /agent/v1/sessions/:id/stream         event stream
GET  /agent/v1/sessions/:id/usage          tokens and cost
GET  /agent/v1/health
```

A message to a parked session can answer it in words, on every channel. An approval answers to its options by id, label or number, in any case: **approve** or **1** approves and **deny** or **2** denies the oldest open approval (from the person who asked, or whoever its `approvers` policy allows, when it has one). A number, a label or free text answers a question. Any other message, "yes" or "ok" included, is an ordinary message: from the person who asked, it withdraws the open requests (see Slack below).

Events are append-only rows with a per-session index. Each turn, model call, tool call, approval or question, and compaction ends with one `*.settled` event carrying its `outcome` (`turn.settled`, `call.settled`, …); [docs/runtime.md](docs/runtime.md#events) lists them all. The stream endpoint serves Server-Sent Events (SSE) or NDJSON (`?format=ndjson`) and replays from any cursor (`?start_index=N`); the same table is your audit log.

`GET /agent/v1/sessions/:id/usage` reports the session's tokens and cost, summed from the per-attempt usage ledger, the same numbers the budgets enforce (retries count; compaction never shrinks them). The dev UI shows the same panel.

## Connections

A connection declares a remote MCP server whose tools the agent can discover and call:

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

Remote tools stay out of the model's toolset: the model finds them with the built-in `connection_search` tool and runs them with `connection_call` as `linear__search_issues`, so the context stays small however many connections you declare. Every tool result, remote or authored, is cut at `config.max_tool_result_bytes` (100 KB by default), with a note the model reads. The connection's `approval` policy (default `:always`) gates every call with the same parking machinery as authored tools; the approval record carries the qualified tool name and the model's arguments, and a resumed session reconnects on its own. [docs/connections.md](docs/connections.md) has the full guide.

## Slack

Two credentials and the agent answers mentions in threads:

```ruby
# agent/channels/slack.rb
Xeno.channel :slack do
  signing_secret ENV["SLACK_SIGNING_SECRET"]
  bot_token     ENV["SLACK_BOT_TOKEN"]
end
```

Standalone apps load these from `.env`; in a Rails app, `Rails.application.credentials` works here too.

Point your Slack app's Events API **and** Interactivity Request URL at `POST /agent/v1/channels/slack/events`; one URL serves both. xeno verifies signatures in constant time, answers the URL handshake, dedupes retries, and acks inside Slack's 3-second window. Mentions and direct messages start sessions, and each thread is one session. A later mention in the thread continues it; with `thread_replies true` (below), any reply does.

When the agent parks on an approval, a Block Kit card lands in the thread: the tool's label and preview with **Approve**/**Deny** buttons. Questions with choices get option buttons the same way. A click resolves the request as the clicking user and replaces the card with the outcome; buttons, thread replies, and the dev UI can never double-resolve the same request. Thread replies follow the plain-text protocol every channel shares:

- **approve** or **deny** (any case), or **1** or **2**, settles an approval
- a number ("2") or a label ("tuesday") picks a choice
- any text answers a free-form question
- any other reply from the person who asked withdraws the requests still open (the calls do not run) and the agent reads it in the same turn; anyone else's reply waits for the turn to end

Anyone in a thread the agent owns may post, and each person's turns run as them. Only the person who asked can answer an approval: the one whose message started the turn that asked for the call. Anyone else's click gets a short note only they see and leaves the card in place, and their **approve** or **deny** reply waits like any other message of theirs. To change who may answer, give the tool or connection an `approvers` policy, which replaces that rule ([docs/connections.md](docs/connections.md#who-may-answer)). Questions take an answer from anyone in the thread.

While the agent works, a reply from the person whose turn it is joins that turn at the next model call. Replies post at turn completion by default; `stream_replies true` in the channel block opts into post-then-edit streaming.

Files shared in the thread become attachments the model can read; add the `files:read` scope to your Slack app. Size and type caps apply (see below); a file over the caps is skipped with a logged warning while the message still lands.

`thread_replies true` in the channel block opts into thread continuity: once the agent owns a thread, bare replies continue the session without mentioning the bot again. Your Slack app then also needs the `message.channels` event subscription and `channels:history` scope (`message.groups`/`groups:history` for private channels). Replies that mention anyone are left to the mention flow, and a thread the agent doesn't own is never picked up.

Scopes and event subscriptions at a glance: `app_mentions:read` + `chat:write` and the `app_mention` event (base), `im:history` and the `message.im` event (DMs), `files:read` (inbound attachments), `channels:history` and the `message.channels` event (thread continuity).

## Attachments

Inbound files reach the model as RubyLLM attachments, stored via ActiveStorage on the user's message row so they survive restarts and replays like everything else. Three ways in: multipart `files` on the HTTP endpoints, the dev UI's file picker, and Slack shares. Three caps guard the door, checked before a byte is stored, and a rejected request keeps none of its files:

```ruby
Xeno.configure do |config|
  config.max_attachment_bytes = 10.megabytes            # nil = unlimited
  config.attachment_content_types = %w[image/* application/pdf text/plain]
  config.max_attachments_per_message = 10               # nil = unlimited
end
```

Standalone apps get ActiveStorage automatically (files under `storage/files`). In mounted apps, `bin/rails g xeno:install` copies ActiveStorage's migrations; an app that installed xeno before that runs `bin/rails active_storage:install` and migrates once.

## Testing your agent

`require "xeno/test_helper"` gives your suite the same engine xeno's own tests run on: `Xeno::FakeLLM`, a scripted offline stand-in for the model, and assertions for the park/resume arc (`assert_parked`, `agent_reply`). Script the model per test, drive the agent exactly like production does, and assert your tools' side effects, fully offline. The worked example is in [docs/testing.md](docs/testing.md).

## Schedules

A schedule is a markdown file with a cron line:

```markdown
---
cron: "0 9 * * 1"
---
Summarize the week's activity and post highlights to the team.
```

`bin/rails xeno:schedules:sync` compiles `agent/schedules/*.md` into Solid Queue recurring entries in `config/recurring.yml`, together with the entry that runs the reaper every minute; standalone apps sync at boot. A mounted app on Solid Queue runs it once after install and after each schedule change; on another queue backend, run `bin/rails xeno:reap` every minute instead. Development never fires on cadence: trigger by name via the dev endpoint. Schedule runs execute under the app principal and cannot wait on a human, so a gated tool deterministically fails the run.

## Configuration

Standalone apps configure in `agent/agent.rb`; mounted apps use `config/initializers/xeno.rb`:

```ruby
Xeno.configure do |config|
  # Fail closed: outside development, every endpoint except health and the Slack
  # webhook returns 401 until you set this.
  # The truthy return value becomes the principal: the owner of the sessions
  # it creates, and who the turns its messages start run as.
  config.authenticate = ->(request) do
    token = request.headers["Authorization"]&.delete_prefix("Bearer ")
    { "user" => "api" } if ActiveSupport::SecurityUtils.secure_compare(
      token.to_s, ENV["XENO_API_KEY"].to_s
    )
  end

  config.max_steps = 20               # per-turn model-call budget
  config.turn_stale_after = 5.minutes # dead-worker takeover window
end
```

Every knob is listed in [docs/configuration.md](docs/configuration.md).

In development, with no lambda configured, the endpoints stay open so the dev UI and local `curl` work. In every other environment the absence of a checker is a 401.

The principal is also the ownership boundary: a session belongs to the principal stamped at creation, and every session-scoped endpoint returns 404 for any other principal. A turn runs as the principal whose message started it: its tools and dynamic instructions see that principal (`principal` in a tool body, `context.principal` in `instructions.rb`), and on every channel only that principal answers the turn's approvals, unless an `approvers` policy decides otherwise. Over HTTP that is always the session's owner; in a shared Slack thread it is whoever posted. See `docs/runtime.md` for the authorization rules.

### Model registry

Model ids resolve against RubyLLM's registry, and models released after the gem's catalog snapshot need a registry refresh before they resolve. Standalone apps refresh automatically on first boot, right after the boot-time migrations (skip with `XENO_SKIP_MODEL_REFRESH=1`). To refresh later, run it manually:

```bash
# mounted
bin/rails runner "RubyLLM.models.refresh"
```

```bash
# standalone
bundle exec ruby -r dotenv/load -r xeno/standalone -e 'Xeno.rails_app; Xeno.definition; RubyLLM.models.refresh'
```

Or bypass the registry per model with `model "the-id", provider: :openai, assume_model_exists: true`. Automatic compaction then needs `config.compaction_context_window`, since the registry cannot supply the window.

## Security model

xeno runs tools inside your app on purpose:

- There is no sandbox and no `bash` tool. The model's only execution surface is the tools you write.
- That power cuts both ways: prompt injection reaches whatever your tools expose. Keep parameters narrow and typed, scope queries to the principal the call runs as (`principal` in a tool), authorize inside tools with your existing layer, and treat tool output fed back to the model as untrusted.
- Approvals are the guardrail. Gate anything irreversible or externally visible with `:always`. `:once` asks until someone approves, then lets later calls to the same tool run for the rest of the session, whatever their arguments; the approval card says so.
- Webhooks verify signatures in constant time, HTTP auth fails closed, and the dev UI and dev endpoints answer 404 outside development (unless `XENO_DEV_ROUTES=1` is set).

## Known limitations

- SSE holds a thread per client, which is fine for dev UIs and small deployments. Catch-up reads are batched so reconnects on long sessions stay bounded.
- SQLite and PostgreSQL are the tested databases; the suite runs on both. MySQL is untested and has known caveats.
- Model calls are at-least-once: a step interrupted mid-flight repeats its model call. Tool calls are at-most-once: a call that had started when its process died does not run again, approved or not, so it may have run fully, partly or not at all. Give irreversible tools a stable operation id, or have them check whether the work already happened. Consumers dedupe events by `(session, index)`.
- Cancellation is cooperative and lands at the next step boundary. A tool call already running finishes first. A model call in flight also finishes, unless RubyLLM's own check, made at most once a second, cuts it short. A parked turn cancels at once.
- Sessions retire explicitly: `reset` is the only terminal transition. It denies any approval still waiting, so a late click runs nothing.
- One agent per app.

## Upgrading

To move an app from 0.0.2, follow [docs/upgrading.md](docs/upgrading.md): drain the workers, update the gems, run the new migrations, and rename hooks on old event names.

## Development

```bash
bin/rails test                     # the whole suite: offline, deterministic fake LLM
script/demo.sh                     # the kill -9 demo, narrated
script/verify_generators.sh        # generators against a fresh rails new app
script/verify_standalone.sh        # the standalone one-process arc
script/verify_upgrade.sh           # 0.0.2 apps upgraded to this checkout (needs network)
```

Tests run against a scripted fake model server, with no network and no keys. The kill-and-resume arcs use real processes and real signals.

## Status: beta (0.0.x)

xeno is in beta and under active development. APIs may change between releases. [CHANGELOG.md](CHANGELOG.md) and [docs/upgrading.md](docs/upgrading.md) say what changed. It runs on the released RubyLLM 2.2.

MIT License.
