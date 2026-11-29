# Getting started

This guide builds one small agent two ways: as a standalone app, and inside a Rails app you
already have. Each path sends a first message in the dev UI, adds a tool that asks before it
runs, approves a call, and connects Slack.

You need Ruby 3.2 or newer and an API key for a model provider that RubyLLM supports. The
examples use Anthropic. With no key yet, the fake model in the
[testing guide](testing.md#trying-the-agent-without-a-model-key) can answer instead.

## Standalone

A standalone app is a directory with your agent in it. The Rails app lives inside the gem.

### 1. Create the app

```bash
gem install xeno
xeno new my-agent
cd my-agent
bundle install
```

`xeno new` writes:

```text
my-agent/
├── agent/
│   ├── agent.rb        # the model and its provider key
│   ├── instructions.md # the system prompt
│   ├── tools/          # one tool per file
│   ├── connections/    # remote MCP servers; connection.rb.example shows one
│   ├── skills/         # instructions loaded on demand; SKILL.md.example shows one
│   └── memory/         # what the agent remembers; memory.rb.example shows one
├── AGENTS.md           # points coding agents at the gem's docs (CLAUDE.md includes it)
├── CLAUDE.md
├── Gemfile
├── config.ru
└── .gitignore
```

The app keeps its data under `storage/`, created on first boot: one SQLite file, and any
files people send.

### 2. Give it a model

Put the key in `.env`, which the app reads at boot:

```bash
echo 'ANTHROPIC_API_KEY=your-key' >> .env
```

In `agent/agent.rb`, uncomment the two lines that pass the key to RubyLLM and pick a model:

```ruby
RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }

Xeno.agent do
  # Any RubyLLM model id. Options: provider:, assume_model_exists:, protocol:.
  model "claude-sonnet-4-6"
end
```

Any provider RubyLLM supports works the same way. Check the result:

```bash
xeno info
```

`xeno info` prints the resolved agent: its model, instructions and tools. While the model's
provider has no key, it shows a warning under Diagnostics that names the setting. The first
run also creates the database and fetches RubyLLM's model registry
(`XENO_SKIP_MODEL_REFRESH=1` skips the fetch).

### 3. Send a first message

```bash
xeno server
```

One process serves the web requests and runs the jobs. Open
<http://localhost:3000/agent/dev>, type a message and send it. The page shows the reply when
the turn ends, and the event list beside it shows each step. `PORT=3001 xeno server` uses
another port.

### 4. Add a tool that asks first

Create `agent/tools/charge_card.rb`. The file name is the tool's name, and the class is named
after the file:

```ruby
class Xeno::Tools::ChargeCard < Xeno::Tool
  description "Charge the customer's card. Irreversible."
  parameter :amount_cents, type: :integer, description: "Amount in cents"

  approval :always

  def execute(amount_cents:)
    # Stands in for a payment call: it writes one line you can check.
    File.open(Rails.root.join("charges.log"), "a") { |f| f.puts("charged #{amount_cents}") }
    { status: "charged", amount_cents: amount_cents }
  end
end
```

The running server picks the file up, and `xeno info` now lists `charge_card`. `approval
:always` makes the agent ask before every call.

Edits to files under `agent/`, `instructions.md` included, apply from the next turn.

### 5. Approve a call

Start a new conversation in the dev UI: "Charge $42 for my upgrade." The model calls
`charge_card`, and the turn parks. The session page shows the call and its arguments under
"waiting on you", with **Approve** and **Deny** buttons. No process waits for you: the
approval is a row in the database.

Click **Approve**. The turn resumes, the tool runs, and the agent answers. `charges.log` has
one line.

Parking survives restarts. Ask for another charge, stop the server while the approval waits
(Ctrl-C, or `kill -9`), start it again, and approve: the turn goes on from where it stopped.

You can also answer in the reply box. **approve** or **1** approves and **deny** or **2**
denies, in any case. Any other reply withdraws the request: the call does not run, and the
agent reads your message in the same turn.

### 6. Add Slack

Create `agent/channels/slack.rb`:

```ruby
Xeno.channel :slack do
  signing_secret ENV["SLACK_SIGNING_SECRET"]
  bot_token     ENV["SLACK_BOT_TOKEN"]
end
```

Then set up a Slack app at <https://api.slack.com/apps>:

1. Under **OAuth & Permissions**, add the bot token scopes `app_mentions:read` and
   `chat:write`, and install the app to your workspace. Copy the bot token (`xoxb-…`).
2. Under **Basic Information**, copy the signing secret.
3. Add both to `.env` and restart `xeno server`, which reads `.env` at boot:

   ```bash
   echo 'SLACK_SIGNING_SECRET=your-signing-secret' >> .env
   echo 'SLACK_BOT_TOKEN=xoxb-your-bot-token' >> .env
   ```

4. Slack must reach the server over HTTPS. In development, run a tunnel to port 3000 and use
   its public URL.
5. Under **Event Subscriptions**, turn events on, set the Request URL to
   `https://<your-host>/agent/v1/channels/slack/events`, and subscribe to the bot event
   `app_mention`. Slack checks the URL straight away, so the server must be running.
6. Under **Interactivity & Shortcuts**, turn it on with the same Request URL. The Approve and
   Deny buttons post there.
7. Invite the bot to a channel (`/invite @your-app`) and mention it.

The agent answers in a thread, and each thread is one session. Ask it to charge $42: the
approval card lands in the thread with Approve and Deny buttons. Only the person whose message
led to the call can answer it. The [README's Slack section](../README.md#slack) covers direct
messages, files, replies without a mention and streamed replies.

## In an existing Rails app

The app needs Rails 8.1.4.1 or newer.

### 1. Install

```bash
bundle add xeno
bin/rails g xeno:install
bin/rails db:migrate
```

The generator:

- writes `config/initializers/xeno.rb`, where the HTTP auth check and the other settings go;
- mounts the engine at `/agent` in `config/routes.rb`;
- copies xeno's migrations, and Active Storage's when the app loads Active Storage, since
  RubyLLM keeps message attachments there;
- creates `agent/` with `agent.rb`, `instructions.md`, `tools/`,
  `connections/connection.rb.example`, `skills/SKILL.md.example` and
  `memory/memory.rb.example`.

### 2. Give it a model

Pass the key to RubyLLM in an initializer. Read it from the environment, as here, or from
`Rails.application.credentials`:

```ruby
# config/initializers/ruby_llm.rb
RubyLLM.configure { |c| c.anthropic_api_key = ENV["ANTHROPIC_API_KEY"] }
```

Pick the model in `agent/agent.rb`:

```ruby
Xeno.agent do
  # Any RubyLLM model id. Options: provider:, assume_model_exists:, protocol:.
  model "claude-sonnet-4-6"
end
```

`bin/rails xeno:info` prints the resolved agent and warns while the key is missing.

### 3. Jobs

Each turn runs as an Active Job job. In development a new Rails app runs jobs inside the
server process (the `:async` adapter), so this guide needs nothing more.

In production, use a queue backend that keeps jobs across restarts. With Solid Queue, also
run `bin/rails xeno:schedules:sync`. It adds the reaper to `config/recurring.yml`, and the
reaper restarts, every minute, any turn whose worker died. On another backend, run
`bin/rails xeno:reap` every minute instead.

### 4. Send a first message

```bash
bin/rails server
```

Open <http://localhost:3000/agent/dev> and send a message. In development xeno's endpoints
need no auth; step 7 sets it up for everywhere else.

### 5. Add the tool

```bash
bin/rails g xeno:tool ChargeCard
```

This writes `agent/tools/charge_card.rb` with a placeholder body. Replace it with the tool from
[step 4 of the standalone path](#4-add-a-tool-that-asks-first). In development, edits to files
under `agent/`, `instructions.md` included, apply from the next turn.

### 6. Approve a call

The dev UI works as in [step 5 of the standalone path](#5-approve-a-call). The same arc
works over HTTP, which is how your own client talks to the agent:

```bash
curl -s -X POST localhost:3000/agent/v1/sessions \
  -H 'Content-Type: application/json' -d '{"message": "Charge $42 for my upgrade"}'
# {"session_id":3,"continuation_token":"http:..."}

curl -sN --max-time 2 'localhost:3000/agent/v1/sessions/3/stream?format=ndjson&start_index=0' \
  | grep interaction.opened
# {"type":"interaction.opened","data":{"turn_id":3,"action_id":2,...,"tool":"charge_card",...}}

curl -s -X POST localhost:3000/agent/v1/sessions/3/inputs \
  -H 'Content-Type: application/json' -d '{"action_id": 2, "decision": "approve"}'
# {"action_id":2,"status":"approved","turn_status":"pending"}
```

Use the ids your own responses show. The stream stays open for new events; `--max-time 2`
only ends the read. The [README](../README.md#sessions-over-http) lists every endpoint.

### 7. Set up auth

Outside development, every endpoint except health and the Slack webhook answers 401 until
`config.authenticate` is set in `config/initializers/xeno.rb`. The lambda gets the request,
and what it returns becomes the principal: the owner of the sessions it creates, and who the
turns its messages start run as. The [README](../README.md#configuration) shows one.

### 8. Add Slack

Create the same `agent/channels/slack.rb` as in
[step 6 of the standalone path](#6-add-slack), reading the secrets from the environment or
`Rails.application.credentials`, and set up the Slack app the same way. The Request URL is
your app's host followed by `/agent/v1/channels/slack/events`.

## Next

- [Authoring an agent](authoring.md): every file under `agent/`, in detail.
- [Testing your agent](testing.md): tests against the fake model.
- [Connections](connections.md): remote tools over MCP.
- [Configuration](configuration.md) and [the runtime](runtime.md).
