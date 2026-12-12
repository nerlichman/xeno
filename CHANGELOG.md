# Changelog

Format follows [Keep a Changelog](https://keepachangelog.com); versions follow
[SemVer](https://semver.org). **xeno is in beta and under active development. APIs may
change between releases.** This changelog and [docs/upgrading.md](docs/upgrading.md) say
what changed.

## [Unreleased]

### Added

- Schedules can deliver their answer: `deliver_to: "slack:C0123ABC"` in a schedule's front
  matter posts the run's final answer to that Slack channel id as a new message when the run
  completes. A schedule without it behaves as before. Guide: docs/authoring.md.
- `Xeno::FakeSlack` ships with `require "xeno/test_helper"`: a fake Slack Web API that records
  the messages and cards the Slack channel posts, plus `Xeno::FakeSlack.signed_event` and
  `signed_interaction` to send correctly signed events and button clicks, so an app can test
  its Slack channel offline. Guide: docs/testing.md.
- Memory: `agent/memory/<slot>.rb` declares a memory slot, named by the file, with a `scope`
  (`:session`, `:principal` or `:agent`), an optional `description` and `recall_limit`, and an
  `approval` policy for saving and forgetting. Records are rows of a new `xeno_memories` table in
  the app's own database; saving under an existing key replaces the record. Before each model
  call the records for the turn's scope are shown to the model as a user message outside the transcript, so
  compaction never drops them, up to `recall_limit` bytes with the newest first and a note of
  how many were left out. The model reads and writes a slot with `<slot>__remember`,
  `<slot>__forget` and `<slot>__search`, which run through the runner like any call. A
  `:principal` slot only reads and writes the records of the principal the turn runs as, and a
  turn without one has no access to it. `xeno info` lists slots with their scope and record
  counts and reports an invalid slot file. `xeno new` and the install generator add
  `agent/memory/memory.rb.example`. New migration `create_xeno_memories`: mounted apps run
  `bin/rails xeno:install:migrations` and `db:migrate`. A tool file may not start with a slot's
  name followed by `__`, and a slot may not share a name with a connection. Guide:
  docs/authoring.md.
- Skills: `agent/skills/<name>/SKILL.md` in the open Agent Skills format, with `name` and
  `description` in the front matter and the instructions as the body. The system prompt lists each
  skill's name and description; the model loads one with the built-in `load_skill` tool, and can
  read a file inside the skill's folder by its path. Reads cannot leave the folder, the result is
  cut at `max_tool_result_bytes`, loading never needs approval, and skills never run code.
  `xeno info` lists skills and reports a missing or invalid `SKILL.md`, a name that differs from
  the folder, and a missing description. `xeno new` and the install generator add
  `agent/skills/SKILL.md.example`. `load_skill` is now a reserved tool name. Guide:
  docs/authoring.md.
- MCP connections: `agent/connections/<name>.rb` declares a remote MCP server
  (Streamable HTTP or stdio, official `mcp` gem 1.10 to 1.13). A stdio server
  gets only the variables its `env:` sets plus a few basics such as `PATH` and `HOME`;
  `inherit_env: true` hands it the whole environment. Remote tools
  stay out of the toolset; the model discovers them with the built-in
  `connection_search` tool and runs them with `connection_call` under
  `<connection>__<tool>` names. Connection-level approval policies gate every
  call (default `:always`), the approval record carries the qualified name and
  the model-authored arguments, and nothing about a connection is serialized:
  a resumed session reconnects on first use. Remote tools whose names break
  MCP's naming rule are skipped at discovery with a warning, like tools with
  invalid schemas. Each connection connects under its own lock, so a slow
  server never holds up another; a failed connect closes the stdio child it
  started; and a connection that fails to connect or list its tools is
  reported unavailable at once for 30 seconds instead of costing a timeout per
  search. `transport :http` takes `timeout:` (default 30 seconds per response)
  and `open_timeout:` (default 10), and both transports take `connect_timeout:`
  (default 30), which bounds the whole connect, though the SDK's handshake asks
  the server twice. A call that never reached the server (a
  stdio child that had died, a connection that would not open) retries once on
  a fresh connection. A call that may have reached it is never sent again: one
  that times out or breaks off before its answer arrives ends `interrupted`,
  as a call cut off by a crash does, and the model reads that it may have
  partly run or still be running. A stdio server left that way is closed, so
  the next call starts a fresh one instead of waiting behind it. Calls through
  one stdio connection take turns: a call waits up to `read_timeout` for the
  one in flight, and is not sent if the wait runs out. HTTP calls run side by
  side. Guide: docs/connections.md.
- Approval lambdas (authored tools and connections) may return `:approve` or
  `:deny` to decide without a human; any other truthy return parks as before.
- `approvers ->(ctx) { ... }` on a tool or a connection lets people other than
  the requester answer its approvals; the lambda sees the `responder` on the
  ApprovalContext. A principal it allows may also answer through
  `POST /v1/sessions/:id/inputs` on a session it does not own.
- Turns run as their sender. Every inbound message records who sent it (the
  authenticated principal over HTTP, the user and workspace on Slack, the dev
  UI's principal, the app principal for schedules), and a turn runs as the
  principal of the message that started it. Tools read it as `principal`,
  approval lambdas as `ctx.principal`, dynamic instructions (`instructions.rb`)
  as `context.principal`; `session.principal` stays the owner that HTTP routes
  authorize against. In a shared Slack thread anyone may
  post and each person's turns run as them. Messages queued behind a turn fold
  into one next turn per run of messages from the same sender. Existing turns
  and queued messages take their session's principal when migrating.
- `config.max_tool_result_bytes` (default 100 KB) caps what one tool call
  leaves in the transcript, for authored tools and connection calls alike: a
  longer result is cut before it is stored on the action row and in the
  transcript, ending with a note the model reads. `connection_search` holds
  each hit's description to 2 KB and its parameter schema to 16 KB, and drops
  its lowest-ranked hits to stay under the cap. Compaction cuts each row it
  summarizes to the same size, so one oversized row can no longer stop it.
  Before, one remote call could store megabytes, twice, and every later model
  call sent them again.
- New event `connection.searched` (query + hits).
- Slack thread continuity (opt-in): `thread_replies true` in the channel
  block lets bare replies continue a thread the agent owns, no repeated
  mention needed (`message.channels` subscription + `channels:history`
  scope). Mention-bearing replies stay with the mention flow; unknown
  threads are never picked up.
- Public test helpers (`require "xeno/test_helper"`): `Xeno::FakeLLM`, the
  scripted offline model the gem's own suite runs on, plus park/resume
  assertions (`start_fake_llm`, `assert_parked`, `agent_reply`,
  `assert_turn_finished`). `start_fake_llm` puts RubyLLM's Ollama api base
  back after each test. Guide with a worked example: docs/testing.md.
- Per-session usage surface: `GET /v1/sessions/:id/usage` and a dev UI panel
  report tokens and cost summed from the per-attempt ledger, the same rows
  the budgets enforce, so retries count and compaction never shrinks them.
- Inbound attachments: multipart `files` on the HTTP endpoints, a file picker
  in the dev UI, and Slack file shares (`files:read` scope) become RubyLLM
  attachments on the user message, stored via ActiveStorage so they survive
  restarts and replays. Caps: `config.max_attachment_bytes` (default 10 MB),
  `config.attachment_content_types` (allow list, `image/*` globs) and
  `config.max_attachments_per_message` (default 10), all checked before a byte
  is stored; a rejected request keeps none of its files. Slack downloads stop
  at the size cap even when Slack sends no size, the bot token is only sent to
  Slack's hosts, and a thread reply that carries files is never read as an
  answer, only as a message. Standalone sets ActiveStorage up at boot
  (Disk service under storage/files, image variants off, so no
  image_processing gem is needed); mounted apps run
  `bin/rails active_storage:install` once.
- Slack approvals are Block Kit cards: the tool's label and preview with
  Approve/Deny buttons. Questions with choices render option buttons the
  same way; a click answers as the clicking user, and free-form questions
  stay text-only. Interactivity posts arrive on the same endpoint as
  events (point both Request URLs at `/agent/v1/channels/slack/events`),
  signature-verified the same way. A click resolves as the clicking user and
  replaces the card; buttons and the text protocol never double-resolve. The
  text protocol is unchanged and stays the fallback.
- Tools can describe their calls for approval cards: `self.label(arguments)`
  (one line) and `self.preview(arguments)` (a short block of text). The dev UI
  and Slack render both as written: clamped, escaped, never formatted (Slack
  uses `plain_text`), with the raw arguments kept visible in the dev UI as the
  record of what was approved. Defaults degrade to the previous
  name-plus-arguments rendering.
- Standalone mode now owns its Solid Queue worker config: turn concurrency is
  set by `XENO_TURN_CONCURRENCY` (default 10, was Solid Queue's silent 3), the
  SQLite pool is sized to match, and an app-owned `config/queue.yml` or
  `SOLID_QUEUE_CONFIG` still wins. A value below 1 becomes 1 and one that is
  not a number falls back to 10, each with a boot warning, and the generated
  config is referenced by absolute path. Fiber workers are documented as the
  opt-in high fan-out mode in docs/configuration.md.
- Message rows keep the provider's own reasoning payload (`raw_reasoning`), so a
  transcript replayed to a provider that round-trips reasoning carries it back
  intact.

### Changed

- The dev UI now acts as `{ "user" => "dev" }`, the principal the dev API uses when
  `config.authenticate` is not set. It was `{ "user" => "dev-ui" }`, so an app that maps
  principals to people had to know two names. Sessions started in the dev UI before this change
  keep the old principal.

- `approvers` now replaces the default responder rule instead of adding to it. Without
  `approvers`, only the requester may answer an approval, as before. With it, the policy alone
  decides, so the requester can answer only if the policy allows them, and a policy that
  excludes them stops them approving their own call. If you already use `approvers` and relied
  on the requester always being able to answer, include them in the policy (`ctx.responder ==
  ctx.principal`). A policy that raises still refuses.
- Events have new names, in one shape: each item that runs and ends (a turn,
  a model call, a tool call, an interaction, a context compaction) starts with
  one event and ends with one `*.settled` event carrying an `outcome`, so
  consumers read one event to learn how something ended. Tool calls get one
  `call.requested` per call and a `call.started` when the body is about to
  run; answering an approval or a question now emits `interaction.settled`
  with the `responder`; each model call reports its usage in `usage.recorded`.
  The envelope, one event per row and the per-session index are unchanged.
  Hooks and stream consumers keyed on the old names need the new ones; a hook
  registered under a name nothing emits is flagged in `xeno info` and logged
  as a warning when the agent loads. The dev UI listens to every event.

  | Before | Now |
  |---|---|
  | `session.started` | `session.started` |
  | `session.completed`, `session.failed` | `session.ended` (`outcome`: `completed`; `failed` reserved) |
  | `message.received` | `message.received` |
  | `turn.started` | `turn.started` |
  | `session.waiting` | `turn.paused` |
  | `turn.completed`, `turn.failed`, `turn.cancelled` | `turn.settled` (`outcome`: `completed`, `failed` with `error`, `cancelled`) |
  | `step.started` | `model.started` |
  | `step.completed` | `model.settled` (`outcome`: `completed`, and now also `failed` or `cancelled` when the model call raises) |
  | (none) | `usage.recorded` |
  | `actions.requested` (one per batch, `calls`) | `call.requested` (one per call: `call_id`, `tool`, `arguments`) |
  | (none) | `call.started` |
  | `action.result` (`status`, `withdrawn`) | `call.settled` (`outcome`: `completed`, `failed`, `denied`, `interrupted`, `withdrawn`) |
  | `step.failed` | `call.settled` with `outcome` `failed` and the `error` |
  | `input.requested` (`kind`: `tool`, `question`) | `interaction.opened` (`kind`: `approval`, `question`) |
  | (none) | `interaction.settled` (`outcome`: `approved`, `denied`, `answered`, `withdrawn`, `cancelled`; `responder`) |
  | `connection.searched` | `connection.searched` |
  | `reasoning.completed` | `reasoning.completed` |
  | `message.completed` | `message.completed` |
  | `compaction.requested` | `context.started` |
  | `compaction.completed` | `context.settled` (`outcome`: `completed` with `compacted_messages`; `failed` or `cancelled` when the compaction turn ends otherwise) |
  | `budget.exceeded` | `budget.exceeded` |

  Calls to remote tools now carry the qualified `<connection>__<tool>` name and
  the model's arguments in `call.requested` too (`actions.requested` carried
  the `connection_call` wrapper).
- Steering is the default and joins the running turn. A message from the
  turn's requester reaches the model at the next model call in the same turn:
  executing tools finish first, nothing is cancelled, and the joined messages
  share the turn's step budget; one that arrives while the final answer is
  produced gets one more model call. A joined message whose turn is cancelled
  or fails before reading it becomes a turn of its own. A message to a turn
  that has not started is added to it. Anyone else's message waits for the
  turn to end and becomes its own turn. `steer: false` on the messages
  endpoint (or `receive_message!(..., steer: false)`, or the unchecked dev UI
  box) makes a message wait instead; `steer: true` and `Session#steer!` keep
  working.
  Before, a message queued by default and `steer: true` cancelled the turn.
- A message from the requester to a parked turn withdraws its unanswered
  approvals and questions: each ends denied without running, the model reads
  why, answers already given stand, and the same turn resumes with the
  message. A message that answers the oldest open input answers it instead,
  on every channel: free text, or a choice by number or label, for a question;
  for an approval, one of its options by id or label (`approve`, `deny`, any
  case) or by number (`1`, `2`), when the sender may answer it. Any other text
  is an ordinary message. Others' messages still wait. Before, every unrelated
  message was held until the approval was answered, and only Slack read words
  as answers, with a longer list: `approved`, `yes`, `y`, `ok` and 👍
  approved, and `denied`, `no`, `n`, `reject`, `rejected` and 👎 denied. Those
  are ordinary messages now, so a reply such as "ok" from the requester
  withdraws the approval instead of approving it. The Slack card's buttons, its
  text fallback (now "reply *Approve* (1) or *Deny* (2)") and the dev UI's
  buttons take their labels and order from the same options the text answers
  match, so what they show is always an answer.
- Event and response fields for the above: `message.received` carries
  `joined: true` (with `turn_id`) for a message that joined the active turn
  and keeps `queued: true` for one that waits; its old `steer` field is gone,
  and steering no longer cancels the turn. A withdrawn approval or question
  settles its call and its interaction as `withdrawn`. The messages endpoint
  answers `joined: true` instead of `steered`.
- Tool calls are at-most-once. The runner marks an action `running`, fenced on
  the turn's claim, just before the tool body runs, so a call that had started
  when its process died never runs again on resume, approved or not. Its action
  ends `interrupted` (a new status, also the outcome of its `call.settled`) and
  the model reads that the call did not finish, so its outcome is unknown: it
  may have partly run, or may still be running.
  Cancel, reset and the poison guard settle such a call the same way instead of
  as denied. Calls that never started still run on recovery, and model calls
  stay at-least-once. Before, a call interrupted mid-body ran again.
- Dependencies admit only the minor releases the suite has run on: `ruby_llm`
  `>= 2.2.3, < 2.3` and `mcp` `>= 1.10, < 1.14`. The caps widen in patch
  releases, each once the upgrade is tested. `xeno new` pins `xeno` to the
  minor release that made the app (`gem "xeno", "~> 0.1.0"` from any 0.1
  release) instead of writing a bare `gem "xeno"`.
- xeno runs on the released RubyLLM 2.2 (`ruby_llm >= 2.2.3, < 2.3`) instead
  of a pinned git commit, and requires Rails 8.1.4.1 or newer: 8.1.4 is the
  first release whose JSON decoding works with json 3, and 8.1.4.1 keeps an
  `ActionController::Live` stream from blocking when it is closed or aborted
  with a full buffer, which the event stream endpoint relies on. The scaffold
  Gemfile no longer pins `ruby_llm`.
  Existing installs need the new migrations (`bin/rails xeno:install:migrations`
  then `db:migrate`): the per-attempt usage ledger is now `ruby_llm_usages`, its
  operation check accepts every operation RubyLLM 2.2 records, and the RubyLLM
  tables gain the columns and tables 2.2 reads and writes. Migrate first, then
  restart every worker on the new version at once: a worker still on the old
  version would send RubyLLM's own tool-call ids to the provider. The steps, in
  order: docs/upgrading.md.
- Tool-call ids are RubyLLM's own ids (UUIDs) for calls made after the upgrade:
  `xeno_actions.tool_call_id`, the `call_id` in the `call.*` and
  `interaction.*` events, the ids in `model.settled`'s `tool_calls`, and
  `tool_call.id` inside a tool body. The provider's id is kept in
  `ruby_llm_tool_calls.provider_call_id` and is still the one sent on the wire.
  Rows written before the upgrade keep the provider's id.
- An agent without a `model` line runs on RubyLLM 2.2's default model,
  `gpt-6.1-sol` (it was `gpt-5.4`). Set `model` to stay on a specific one.
- Mounted installs need ActiveStorage's tables: RubyLLM 2.2 declares the message
  attachments itself and loads them with every transcript, so an app that loads
  ActiveStorage without its tables fails on the first session.
  `bin/rails g xeno:install` now copies ActiveStorage's migrations; an existing
  install runs `bin/rails active_storage:install` and migrates once.
- A tool parameter named `tool_call` is reported by `xeno info` and the tool is
  not loaded: RubyLLM passes the call under that keyword.
- xeno's transcript messages never broadcast over Turbo, even when the host app
  sets `RubyLLM.config.broadcast_messages`.
- `approval :once` follows the latest answer. An approval still lets later calls
  to the tool run without asking for the rest of the session, whatever their
  arguments, but a later denial now replaces it, so the next call asks again;
  when the answers to one park disagree, the denial wins. The Slack and dev UI
  approval cards now say that approving covers later calls, and
  docs/connections.md no longer says the opposite.
- Only the requester may answer an approval: the principal of the turn that
  asked for the call, compared by user and workspace on Slack and as a whole
  principal elsewhere. The rule sits in `Xeno::Inputs`, so Slack buttons, Slack
  replies, the HTTP inputs endpoint and the dev UI all apply it; a refused
  answer raises `Xeno::ResponderRefused` (HTTP 403). A Slack click from anyone
  else gets a short note only they see and the card stays; their approve or
  deny reply is held like any other message. Sessions without a principal
  (single-tenant mode) and questions are unchanged. Code that calls
  `Xeno::Inputs.approve!`/`deny!` directly passes the session's principal.

### Fixed

- A host app's RubyLLM `config.context_budget` no longer changes what an agent sends. With
  `per_request` set, tool results could reach the model as a short note in place of the
  result, while the transcript kept them whole.
- In development, an edit to `agent/instructions.md` alone reloads the agent. It
  used to wait for a restart or an edit to a Ruby file under `agent/`.
- The dev UI shows message content as text. It used `simple_format`, which
  keeps tags such as `<img>` and `<a>`, so a tool result could load a remote
  image or show a link the moment the page opened. The page also loads tool
  calls and attachments in one query each instead of one per message.
- Parking is one commit. The turn and session waits, `turn.paused` and a
  record that the channel's input request is owed now commit together, so a
  crash can no longer leave a waiting session without its `turn.paused`
  event. A process killed before posting the Slack approval card no longer
  strands the approval: the reaper delivers the card once the park is older
  than `turn_stale_after`, and its sweep reads only the parks whose card is
  still owed. A turn that parks after its session was reset no longer reopens
  it.
- Resetting a session no longer leaves its parked approvals answerable. `reset`
  settles the unanswered calls as denied, the way cancel does, and cancels the
  waiting and queued turns; a later approval or answer is refused with
  `Xeno::SessionClosed` (HTTP 410), and a click on the old Slack card replaces
  it with "This session was closed." Before, a late approval still ran the tool.
- The mounted quick start works again. `bundle add xeno` on 0.0.2 resolves the
  released RubyLLM 2.2, and the first session failed with
  `unknown attribute 'unlisted_at'`.
- A compaction summary row no longer carries the provider metadata of the
  assistant message it replaced. Thinking, citations, server tool calls and the
  raw provider content all reset when a row is repurposed into a summary.
- A turn whose tool results stop anchoring to their calls now fails
  deterministically (a failed `turn.settled`) instead of spinning the resolve
  loop at full CPU. The runner detects an iteration that leaves the unanswered
  calls exactly as it found them and raises `Xeno::NoProgress`.
- Cancelling a running turn takes effect at its next step boundary. The runner
  now reads the cancel flag before each model call and each tool call; before,
  it relied on RubyLLM, which reads the flag at most once a second, so a turn
  whose model calls and tools were quick ran to the end with the cancel
  ignored. A tool already running finishes first, and calls left without a
  result are settled as denied. A compaction turn reads the flag too, before
  its summary call and before it replaces anything, so a cancel during the
  summary call ends it cancelled with the transcript as it was; before, the
  compaction finished.
- A message to an agent whose model's provider has no API key gets the setup
  steps instead of a raw 500: the environment variable to set and the
  `RubyLLM.configure` line for `agent/agent.rb`. HTTP answers 503 with the
  steps as its `error`, the dev UI shows them, and Slack replies with them in
  the thread; no session or turn starts. A worker that lacks the key fails the
  turn with the same steps as its error instead of retrying it, and settles
  the calls the turn left unanswered as denied, so the session's next turn
  starts from a whole transcript. `xeno info` warns while the key is missing,
  and the README quick start has the key step.
- A standalone app boots with `RAILS_ENV=production`. Eager loading reached the
  engine generator's unused `ApplicationMailer`, which needs Action Mailer, and
  standalone apps do not load it; the mailer is gone.
- Editing a Ruby file under `agent/` while `xeno server` runs no longer leaves every
  route answering 404 until a restart. The reload keeps the standalone routes,
  and the edit applies from the next turn.
- `xeno info` reads `.env`, as `xeno server` does, so it no longer warns that a
  provider key is missing when the key is set there.
- The Slack endpoint and its event job load the agent before looking for the
  Slack channel. In a process that had not used the agent yet, Slack's URL check
  got a 404 and the job dropped the event.

## [0.0.2] - 2026-08-13

**Upgrading from 0.0.1 requires a fresh database.** The migrations were squashed
and the old stamps no longer exist, so there is no migration path forward: the
`0.0.x` beta line reserves exactly this.

### Added

- Interop with RubyLLM's tool approvals. A tool that declares `requires_approval`
  and no xeno `approval` policy parks for approval instead of executing ungated;
  an explicit policy, including `:never`, still wins. Approve and deny decisions
  also land on the standard `ruby_llm_tool_calls.approval` column, so tooling
  built against RubyLLM's convention reads xeno sessions natively.
- Tools that declare a `tool_call:` keyword on `execute` receive the
  `RubyLLM::ToolCall` they were invoked by, so a tool body can read its own
  call id for logging or correlation. Tools without the keyword are called
  exactly as before.

### Changed

- The `ruby_llm` pin moved from `2aaddf96` to `be80b6f1` (145 commits of upstream
  v2 development). No xeno API usage changed; the bundle swaps `ruby_llm-schema`
  for `schematist`. The scaffold Gemfile and README point at the new ref.
- The engine's eight migrations are now two: `create_ruby_llm_tables` and
  `create_xeno_tables`. The old set replayed pre-release history, creating tables
  only to drop them again, through a database no install has ever had. The new
  pair produces the same final schema without the churn, and each
  `ruby_llm_*` table is skipped when the database
  already has it, so a host app that ran ruby_llm's own installer keeps what it
  owns.
- The transcript tables match upstream's current install template: tool calls
  carry `approval`, messages carry `server_tool_calls` and `raw_content`. All
  three are read behind column guards, so behavior is unchanged until the pinned
  ruby_llm persists them.
- The `Gemfile` no longer prefers a local ruby_llm checkout when one happens to
  sit next door. Development bundles the same pinned ref as everyone else.

### Fixed

- Removing an agent's instructions now takes effect at the next turn, the same
  way editing them always has: staging clears the persisted system message when
  nothing resolves, instead of silently keeping the stale one.

## [0.0.1] - 2026-08-07

The first public release of xeno, a framework for durable AI agents built on Rails:

- `agent/` conventions with path-derived names (`agent.rb`, `instructions.md`,
  dynamic `instructions.rb`, `tools/`, `hooks/`, `schedules/`, `channels/`).
- Durable session → turn → step runtime on ActiveJob: atomic claims, fencing tokens,
  heartbeats (including during long calls), checkpoint replay, a reaper for orphaned
  turns, graceful-shutdown handoff, per-turn step budgets.
- Human-in-the-loop parking: tool `approval` policies, `ask_question`, crash-safe
  approve→resume, full text resolution of prompts (labels, indexes, held replies).
- Append-only event stream (SSE + NDJSON) with cursor replay; the events table doubles
  as an audit log.
- Compaction, per-session token budgets, session-scoped state, steering, pending-message
  queueing with drain-on-park.
- Channels: HTTP (fail-closed auth, per-principal session ownership) and Slack
  (signature verification, event dedup, thread sessions, text approvals, optional
  post-then-edit streaming).
- Markdown cron schedules compiled to Solid Queue recurring entries, with dedup.
- Generators (`xeno:install`, `xeno:tool`) and standalone mode: `xeno new my-agent` /
  `xeno server` for one process, sqlite, zero services. Scaffolds include a pinned
  `ruby_llm` Gemfile, dotenv, and an AGENTS.md pointing coding agents at the gem docs.
- Standalone first boot refreshes the model registry after the boot migrations, so
  current model ids resolve without a manual `RubyLLM.models.refresh!`.
- Tracks RubyLLM v2 (unreleased) at a pinned git commit: transcript support tables
  (`ruby_llm_*`), per-attempt usage ledger backing token budgets and compaction.
- Test suite: 180 runs / 987 assertions on SQLite and PostgreSQL, plus end-to-end
  kill-and-resume scripts with real processes and real signals.
