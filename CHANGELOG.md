# Changelog

Format follows [Keep a Changelog](https://keepachangelog.com); versions follow
[SemVer](https://semver.org). **xeno is on the `0.0.x` preview line: any release may
change anything.** `0.1.0` will mark the first release we consider usable in anger:
after RubyLLM v2 GA is absorbed and the API has held still through early-adopter
feedback.

## [Unreleased]

### Added

- MCP connections: `agent/connections/<name>.rb` declares a remote MCP server
  (Streamable HTTP or stdio, official `mcp` gem pinned `~> 1.3`). Remote tools
  stay out of the toolset — the model discovers them with the built-in
  `connection_search` tool and runs them with `connection_call` under
  `<connection>__<tool>` names. Connection-level approval policies gate every
  call (default `:always`), the approval record carries the qualified name and
  the model-authored arguments, and nothing about a connection is serialized:
  a resumed session reconnects on first use. Guide: docs/connections.md.
- Approval lambdas (authored tools and connections) may return `:approve` or
  `:deny` to decide without a human; any other truthy return parks as before.
- New event `connection.searched` (query + hits).
- Slack thread continuity (opt-in): `thread_replies true` in the channel
  block lets bare replies continue a thread the agent owns, no repeated
  mention needed (`message.channels` subscription + `channels:history`
  scope). Mention-bearing replies stay with the mention flow; unknown
  threads are never picked up.
- Public test helpers (`require "xeno/test_helper"`): `Xeno::FakeLLM`, the
  scripted offline model the gem's own suite runs on, plus park/resume
  assertions (`start_fake_llm`, `assert_parked`, `agent_reply`,
  `assert_turn_finished`). Guide with a worked example: docs/testing.md.
- Per-session usage surface: `GET /v1/sessions/:id/usage` and a dev UI panel
  report tokens and cost summed from the per-attempt ledger — the same rows
  the budgets enforce, so retries count and compaction never shrinks them.
- Inbound attachments: multipart `files` on the HTTP endpoints, a file picker
  in the dev UI, and Slack file shares (`files:read` scope) become RubyLLM
  attachments on the user message, stored via ActiveStorage so they survive
  restarts and replays. Caps: `config.max_attachment_bytes` (default 10 MB)
  and `config.attachment_content_types` (allow list, `image/*` globs),
  checked before a byte is stored. Standalone sets ActiveStorage up at boot
  (Disk service under storage/files); mounted apps run
  `bin/rails active_storage:install` once.
- Slack approvals are Block Kit cards: the tool's label and preview with
  Approve/Deny buttons. Questions with choices render option buttons the
  same way; a click answers as the clicking user, and free-form questions
  stay text-only. Interactivity posts arrive on the same endpoint as
  events (point both Request URLs at `/agent/v1/channels/slack/events`),
  signature-verified the same way. A click resolves as the clicking user and
  replaces the card; a dedup claim keeps buttons and the text protocol from
  double-resolving. The text protocol is unchanged and stays the fallback.
- Tools can describe their calls for approval cards: `self.label(arguments)`
  (one line) and `self.preview(arguments)` (markdown). The dev UI renders
  both — clamped, escaped, with the raw arguments kept visible as the record
  of what was approved. Defaults degrade to the previous name-plus-arguments
  rendering.
- Standalone mode now owns its Solid Queue worker config: turn concurrency is
  set by `XENO_TURN_CONCURRENCY` (default 10, was Solid Queue's silent 3), the
  SQLite pool is sized to match, and an app-owned `config/queue.yml` or
  `SOLID_QUEUE_CONFIG` still wins. Fiber workers are documented as the opt-in
  high fan-out mode in docs/configuration.md.
- Message rows keep the provider's own reasoning payload (`raw_reasoning`), so a
  transcript replayed to a provider that round-trips reasoning carries it back
  intact.

### Changed

- The `ruby_llm` pin moved from `be80b6f1` to `9ca2c002` (45 commits of upstream
  work). Existing installs need the new migrations (`bin/rails
  xeno:install:migrations` then `db:migrate`): the per-attempt usage ledger is now
  `ruby_llm_usages`, and its operation check constraint accepts the full set of
  operations the ledger records.

### Fixed

- A compaction summary row no longer carries the provider metadata of the
  assistant message it replaced. Thinking, citations, server tool calls and the
  raw provider content all reset when a row is repurposed into a summary.
- A turn whose tool results stop anchoring to their calls now fails
  deterministically (`turn.failed`) instead of spinning the resolve loop at
  full CPU. The runner detects an iteration that leaves the unanswered calls
  exactly as it found them and raises `Xeno::NoProgress`.

## [0.0.2] - 2026-08-13

**Upgrading from 0.0.1 requires a fresh database.** The migrations were squashed
and the old stamps no longer exist, so there is no migration path forward: the
`0.0.x` preview line reserves exactly this.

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
