# The runtime, precisely

This document ships inside the gem, so coding agents and people can read how the
durability machinery works. The README gives the overview; this page gives the rules.

## Objects

- **Session** (`xeno_sessions`): the durable conversation. Statuses:
  `running | waiting | completed | failed`. Owns one transcript chat, the turn ledger,
  the event stream, and at most one `continuation_token` (channel-owned resume handle,
  unique among ACTIVE sessions). A session stays active indefinitely: turns finishing
  never retire it; **`reset` is the only terminal transition**, and it nulls
  the token (audit copy in `metadata`) so the same handle can start fresh. It also
  disarms what was waiting: unanswered calls settle as denied and waiting or queued
  turns cancel, and a later approval or answer raises `Xeno::SessionClosed`
  (HTTP 410). A running turn stops at its next step boundary. The
  `failed` status and the `failed` outcome of `session.ended` are reserved (never
  produced today).
- **Turn** (`xeno_turns`): one user message (or several, when queued messages fold)
  and all work until the agent responds. One ActiveJob. Statuses:
  `pending | running | waiting | completed | failed | cancelled`. It runs as its
  `principal`, the sender of the message that started it (see Authorization).
- **Action** (`xeno_actions`): one requested tool call: the durability checkpoint and
  the approval state. Statuses: `pending | pending_approval | approved | running |
  completed | failed | denied | interrupted`. `running` means its tool body started;
  `completed` means "executed AND its result row is in the transcript"; both commit
  in one transaction.
- **Event** (`xeno_events`): append-only, per-session dense `index` starting at 0.
  The SSE cursor and the audit log are the same rows.
- **Transcript**: RubyLLM's acts_as integration: xeno owns the chat and message
  rows (`xeno_chats`, `xeno_messages`); RubyLLM owns tool calls, the model
  registry, per-attempt usage, and batches as library records on its own tables
  (`ruby_llm_tool_calls`, `ruby_llm_models`, `ruby_llm_usages`,
  `ruby_llm_batches`), polymorphic toward xeno's classes. No duplication above them.

## The turn loop (TurnRunner)

```
claim! (CAS) → clean crash artifacts → loop:
  unanswered tool calls?  → replay recorded / settle started as interrupted / inject denials / gate / execute
  complete?               → finish
  otherwise               → generate (one model call, step budget, heartbeat)
```

Rules the runner keeps when it drives RubyLLM:

1. Never `complete` (a turn must bound its model calls) or `run_tools`. The runner runs
   each tool call itself: it records who decided an approval and when, marks the call
   started before its body runs so it runs at most once, and writes the action row in
   the same transaction as the result. The runner IS the loop.
2. A process killed during a streamed model call can leave a blank assistant row
   (`before_message` persists it before the HTTP call). RubyLLM does not count a blank
   row as a reply and leaves it out of requests; trailing blank assistant rows are
   still deleted on entry, so no crash artifact stays in the transcript.
3. Tool results are injected via Rails `add_message`, which persists every column the
   message model carries (thinking, citations, reasoning and the raw provider
   content) all survive the round trip.
4. `assume_model_exists` and `protocol` are not persisted; the runner re-applies them
   from the definition on a pristine record every run.

## Claims, fencing, ordering

- **Claim**: single-statement CAS: bump `claim_token` where
  `status='pending' OR (running AND heartbeat stale)`, and no earlier non-terminal
  turn exists in the session (turns run in order). One row updated = you own it.
- **Heartbeat**: touched at step boundaries, and kept alive DURING model calls and
  tool bodies by a sibling beater thread (`config.heartbeat_interval`, default a
  quarter of `turn_stale_after`); a live-but-slow call is never reclaimed
  mid-flight. `Xeno.config.turn_stale_after` (default 5 min) is the dead-worker
  takeover window.
- **Graceful shutdown**: between steps the runner probes
  `config.stopping_check` (default: `queue_adapter.stopping?`, which Solid Queue
  flips when a worker begins stopping). A stopping worker releases the claim
  (status back to `pending`, no `attempts` bump) and re-enqueues the turn, so a
  deploy resumes on the next worker within seconds instead of waiting out the
  staleness window.
- **Fencing**: **turn-row writes** (status transitions, heartbeats, the step budget)
  are `WHERE claim_token = mine`; a reaped zombie fails there and aborts via
  `Xeno::Fenced`. An action's start mark commits with a fenced heartbeat, so a zombie
  never starts a tool body. Other event/action/transcript writes are NOT individually
  fenced: a zombie that dies mid-step can leave a duplicate event or an extra
  tool-result row, which replay and `(session, index)` dedupe absorb. No fencing probe
  runs inside a model call; a fenced-out runner notices at the next turn-row write.
- **Poison guard**: `attempts >= max_turn_attempts` fails the turn at claim time.
  `attempts` counts failures only (transient errors, crash reclaims); approval
  resumes are counted apart (`resumes`) and are unbounded.
- **Reaper**: `Xeno::Reaper.sweep!` (ReaperJob, every minute via Solid Queue
  recurring, whose entry a standalone app writes at boot and a mounted app writes with
  `bin/rails xeno:schedules:sync`; `bin/rails xeno:reap` on other backends) re-enqueues
  turns with no live owner: stale `running` (dead worker, exhausted queue retries), stale `pending`
  (lost job), and `waiting` turns whose every action is resolved (a crash between
  resolve and resume-enqueue). Genuinely parked turns are never re-enqueued; duplicates
  are harmless because the claim CAS decides ownership. A turn parked longer than
  `turn_stale_after` whose input request was never delivered (a crash after the park
  committed) gets it delivered, once.
- **Chaining**: queued messages drain into staged next turns, one per run of
  messages from the same sender, when the session parks or the turn goes terminal
  (and immediately for messages sent to an already-parked session). Messages that
  joined a turn are not drained while it is active (see Steering); if it fails or is
  cancelled before taking them, they drain like the rest. Drained turns DEFER their
  transcript: the user rows are
  written when the runner claims the turn (append + fenced flag flip in one
  transaction: exactly-once), so a parked turn's unanswered tool calls are never
  separated from their results. A terminal turn enqueues the next pending turn
  (later turns can't claim past an active earlier one).

## Crashes during a tool call

Tool calls are at-most-once. Just before a tool body runs (an authored tool,
`connection_search`, `connection_call` or `load_skill`, approved or not), the runner commits the
action as `running` together with a fenced heartbeat. The result and its transcript
row then commit together as `completed` (or `failed`, when the body raised). A replay
that finds a `running` action never runs the call again: the action becomes
`interrupted`, its `call.settled` reports that outcome, and the model reads

```json
{"interrupted":true,"error":"The call did not finish, so its outcome is unknown: it may have partly run, or may still be running. Check before repeating any side effect."}
```

A connection call that times out or breaks off after its request reached the server ends
the same way, in the same run, with the error on its `call.settled` (see Errors in
[connections.md](connections.md)); it is never sent again either.

Settling a turn (cancel, reset, the poison guard, a schedule park, a worker whose
model provider has no key) records a started call the same way, never as denied.
Calls that never started still run on recovery; calls with invalid arguments or an
unknown name never start. What this does not
promise: a call reported as interrupted may have taken effect, and a result lost
between the body returning and its commit is gone. Model calls stay at-least-once: an
interrupted step repeats its model call.

## Tool result size

What one tool call leaves in the transcript is capped at `config.max_tool_result_bytes`
(default 100 KB), for authored tools and connection calls alike, whichever MCP client
served the call. A longer result is cut on a character boundary before anything is
stored, so the action row and the transcript row hold the same bytes, and it ends with
a note the model reads:

```
[Truncated: 102400 of 2000000 bytes shown. Ask for a narrower query or the next page.]
```

`connection_search` holds each hit's description to 2 KB and its parameter schema to
16 KB (a larger schema is left out, with a note), and drops its lowest-ranked hits once
the result would pass the cap, saying how many. A cap, not a transform: whatever fits
passes through as the tool returned it. `nil` turns it off.

RubyLLM's `config.context_budget` does not apply to an agent's chat: every request carries
the results as stored, and a long history is compacted instead.

## Parking

A blocking action (unapproved gated tool, unanswered `ask_question`) flips the action
to `pending_approval`, emits `interaction.opened`, sets turn + session to `waiting`,
and the job returns. Nothing waits. The two waits, `turn.paused`, and a debt for the
channel's input request commit in ONE transaction, under the session row lock (taken
first, as resolving an input and reset take it); queued messages drain and the card is
posted after the commit, and the debt is deleted. A crash before the commit leaves
the turn `running` for the stale-claim takeover, which replays and parks again; a crash
after it leaves the debt, which the reaper pays. The reaper finds unpaid debts in one
query, so a park whose card was delivered costs its sweep nothing, however long it
waits. A session reset while the turn ran is not reopened: the turn settles and cancels
instead.

`Xeno::Inputs.approve!/deny!/answer!` stamp
`resolved_at/resolved_by`, emit `interaction.settled` with the responder, and enqueue
the resume, and only once no blocker remains (resuming with partial tool results is an
invalid provider state). Resolution, the event, the status flip, and the resume
enqueue commit in ONE transaction. On a DB-backed queue
(Solid Queue) a crash can never separate "approved" from "job exists"; on other
backends the reaper's sweeps recover the orphan.

Ungated calls in a mixed batch execute (and are recorded) before the park; the resume
replays them for free. Schedule sessions never park: a blocker deterministically
fails the turn (`schedule runs cannot wait for human input`).

`approval :once` reads the action rows: the latest human answer to that tool's prompts in
the session decides, whatever the arguments. An approval lets later calls run without asking;
a denial makes the next call ask again. The answers to one park count as one answer, and a
denial among them wins. A remembered approval never answers a prompt that is already waiting.

Cancellation is cooperative. Cancelling a running turn sets the chat's persisted
`cancelled` flag, and the runner reads it before each model call and before each tool
call it would run or park, so the cancel lands at the next step boundary: a model call
or tool already in flight finishes, nothing after it starts, calls left without a result
are settled with denial results, and the turn ends `turn.settled` with outcome
`cancelled`. RubyLLM also reads the flag inside a model call, at most once a second, so
a long call can be cut short, ending `model.settled` with outcome `cancelled`. On a
channel that streams (Slack's post-then-edit), that read falls between deltas: the reply
stops where it is, the thread keeps what it showed, and the transcript keeps the streamed
text as a reply marked cancelled. A cancel that arrives while the model writes the final
answer is too late unless that read cuts the call: the turn completes, and the next turn
clears the flag when it starts. A compaction turn reads the flag before its summary call
and again before it replaces anything; its summary call never reads it, so a cancel
during the call lands when it returns, and the compaction ends `cancelled` with the
transcript as it was. A parked turn cancels instantly (its dangling tool calls are
settled with denial results first, so the session keeps chatting).

**Steering** is the default for every message (`Session#receive_message!`, the
messages endpoint, the dev UI, Slack). Every arriving message takes the session row
lock, as parking, resolving and reset do, and then goes one of these ways:

- **No active turn**: it stages a new turn.
- **A running or not-yet-started message turn, and the sender is its requester**: it
  joins the turn. It waits as a queue row bound to the turn, and the runner appends
  it at the next model boundary, once every call of the last step has its result;
  an executing tool finishes first. Same turn, no cancel; joined messages share the
  turn's `max_steps`. A message that joins while the final answer is being produced
  gets one more model call in the same turn: the answer already produced is
  delivered first. Completing a turn re-checks for joined messages under the session
  row lock, so a message that joins at the last moment is never stranded.
  `steer: false` (HTTP, `receive_message!`, the unchecked dev UI box) makes it wait
  instead.
- **A parked turn**: a message that answers the oldest open input answers it: for
  an approval, an option by id or label (`approve`, `deny`, any case) or by number
  (`1`, `2`), from someone who may answer it (see Authorization); any text for a
  free-form question; a choice by number or label.
  Otherwise, from the requester, it withdraws every unanswered approval and question
  (each ends `denied` without running, and the model reads why) while answers
  already given stand, and the same turn resumes with the message. `steer: false`
  makes no difference here: the turn cannot end until its requester acts. A message
  that joined while the turn ran withdraws the prompts the turn then asks for,
  instead of parking on them.
- **Anything else** (another sender, `steer: false`, a compaction turn) waits for
  the turn to end and becomes a turn of its own, under its sender.

`Session#steer!` is the same call with `steer: true`.

## Events

Envelope: `{ type, data, meta: { index, at } }`. One event per row. Emission is
race-safe (unique index + retry). Re-emission after a replayed step appends new
indexes; consumers dedupe by `(session, index)`.

Items that run and end (a turn, a model call, a tool call, an interaction such as an
approval or a question, and a context compaction) start with one event and end
with one `*.settled` event carrying an `outcome`. A consumer that wants to know how
something ended reads one event, not one per ending. New outcomes may appear in
later releases, so keep a default branch.

| Event | When | Data |
|---|---|---|
| `session.started` | a session opens | `agent`, `channel` |
| `session.ended` | `reset` retires it | `outcome`: `completed` (`failed` is reserved; nothing emits it yet) |
| `message.received` | a user message arrives | `content`, `attachments` (a count, when files came), `turn_id`, `joined: true` when it joined the active turn, `queued: true` when it waits for the turn to end |
| `turn.started` | a turn is staged | `turn_id`, `sequence` |
| `turn.paused` | the turn parks on an approval or a question | `turn_id` |
| `turn.settled` | the turn ends | `turn_id`, `sequence`, `outcome`: `completed`, `failed` (with `error`) or `cancelled` |
| `model.started` | a model call begins (one step) | `turn_id`, `step` |
| `model.settled` | the model call ends | `turn_id`, `step`, `outcome`: `completed` (with `tool_calls`: ids and names), `failed` (with `error`) or `cancelled` |
| `usage.recorded` | after each model call that wrote usage | `turn_id`, `step`, and what its attempts added to the usage ledger: `input_tokens`, `output_tokens`, `cache_read_tokens`, `cache_write_tokens`, `thinking_tokens`, `total_cost`, `entries` |
| `call.requested` | the model asks for a tool call, one event per call | `turn_id`, `step`, `call_id`, `tool`, `arguments` |
| `call.started` | the call's body is about to run (the start mark committed) | `turn_id`, `call_id`, `tool` |
| `call.settled` | the call's result is in the transcript | `turn_id`, `call_id`, `tool`, `outcome`: `completed`, `failed` (with `error` when it raised), `denied`, `interrupted` (with `error` when a connection call timed out or broke off) or `withdrawn` |
| `interaction.opened` | an approval or a question waits for a person | `turn_id`, `action_id`, `call_id`, `kind` (`approval` or `question`), `tool`, `arguments` |
| `interaction.settled` | it ends | the same ids, `kind`, `tool`, `outcome`: `approved`, `denied`, `answered`, `withdrawn` or `cancelled`, and the `responder` (the principal who answered; `null` when nobody did) |
| `connection.searched` | a `connection_search` call | `query`, `hits` |
| `reasoning.completed` | a final answer carried reasoning | `turn_id`, `thinking` |
| `message.completed` | the agent's final answer for a model call | `turn_id`, `content` |
| `context.started` | a compaction turn is staged | `turn_id`, `reason`, and `used`/`limit` when automatic |
| `context.settled` | the compaction ends | `turn_id`, `outcome`: `completed` (with `compacted_messages`, 0 = nothing to compact), `failed` or `cancelled` |
| `budget.exceeded` | a token budget stops the turn | `turn_id`, `axis`, `used`, `limit` |

Notes: calls to remote tools are ordinary tool calls: every `call.*` and
`interaction.*` event carries the qualified `<connection>__<tool>` name and the
model's arguments, as the action row does (see [connections.md](connections.md)). A
call that asks for approval settles after its interaction: `call.settled` comes when
its result reaches the transcript, on the resume, so a denial or a withdrawal shows
up twice, once per item. A call denied by an approval lambda never opens an
interaction. `context.settled` with `completed` commits atomically with the rewritten
transcript. Live streaming deltas are not part of this release; `message.completed`
is the durable completion signal. A process killed mid-item leaves its start event
without a settled one; the replay settles the item it resumes (a started call as
`interrupted`) and repeats an interrupted model call under a new `model.started`.

## Hooks

`agent/hooks/*.rb`: observe-only handlers for stream events:

```ruby
Xeno.hook "turn.settled" do |event|
  # event: event_type, data, index, session
  Metrics.increment("agent.turns", tags: [ event.data["outcome"] ])
end

Xeno.hook "*" do |event| ... end    # every event
```

A hook registered under a name xeno never emits (a typo, or an event since renamed)
would never fire: it shows up in `xeno info` and as a logged warning when the agent
loads.

Handlers fire AFTER the event row commits (never inside the emitting
transaction), typed handlers before the wildcard. They are observe-only: return
values are ignored, nothing can be vetoed, no model context can be injected, and
a raising handler is logged and skipped: a hook can never break the runtime
or fail the turn.

**Hooks are at-least-once.** Replayed steps re-emit new events with new indexes.
Key once-per-step side effects on `(turn_id, step)` from the event data; key
stored content on `(session_id, index)`.

## Budgets

Per-session token caps, enforced BEFORE each model call from the persisted
per-attempt usage ledger (`ruby_llm_usages`: the provider's own counts,
summed across every attempt of the session's chat, retries included). Input and
output are checked independently; the call that crosses a cap is allowed to
finish; the NEXT call trips, raising a deterministic failed `turn.settled` preceded
by a `budget.exceeded` event (`axis`, `used`, `limit`). The session stays `running`
and later turns fail the same way until `reset` retires it (a fresh session has
fresh usage).

The ledger survives compaction: compacting a session shrinks its context, never
its counted spend. (Before the ledger, usage lived on message rows and compaction
destroyed them: sessions could compact their way back under a budget. That was
accidental; cost already incurred stays counted.)

Configuration: global `config.max_input_tokens_per_session` /
`config.max_output_tokens_per_session` (nil = unlimited); per-agent override in
agent.rb via `limits input_tokens:, output_tokens:` (`false` disables an axis
even when a global cap exists). The compaction summarizer's own call is not chat
usage and does not count against the caps.

## Session state

`Session#state` (and `state` inside any `Xeno::Tool` body) is the per-session KV
store: `get`/`[]`, `update` (locked merge), `set`, `delete`, `to_h`. Values are
JSON-typed: symbols stringify, unserializable values raise `Xeno::Error` before
anything is written. Reads always hit the database, so a tool running in a fresh
worker sees what the last worker wrote; state survives restarts and `kill -9`
because it is just a column (`xeno_sessions.state`). It never crosses sessions and
`reset` clears it.

**This is working state for one conversation, not long-term memory.** Anything
that should outlive the session (user preferences, learned facts) belongs in a
memory slot (see Memory below) or in your own models.

## Memory

A memory slot (`agent/memory/<slot>.rb`, see [authoring.md](authoring.md#memory)) keeps
records in `xeno_memories`, one row per slot, scope key and record key. The scope key is
`session:<id>`, `agent`, or `principal:` and a digest of the principal with Slack's `channel_id`
left out, so a person is the same person in every channel. Saving under a key that exists
replaces the content; there is no version history.

**Recall.** Before every model call the runner builds the text of the records for the turn's
scope and adds it to the request as a user message, labelled as recalled data and placed just
before the latest user message. It exists only for that call: it is not a `xeno_messages` row,
so compaction and the event stream never see it and the transcript never holds it. It is a user
message, not part of the system prompt, because records are text people wrote and must not carry
the prompt's authority. The system prompt and everything before the recall are the same bytes
whatever the records say, so a provider's prompt cache holds up when a record changes. Slot by
slot the text lists the newest records first, up to the slot's `recall_limit` bytes, and says how
many were left out. Nothing is added when a slot has no records. The text is built again for
every call, so a record saved in step one shows from step two. The recall sits next to the user
message it precedes, so it is a second consecutive user message; RubyLLM sends such messages
as they are, and the provider APIs accept consecutive user turns.

**Tools.** `<slot>__remember`, `<slot>__forget` and `<slot>__search` are built-in tools like
`load_skill`: an action row, `call.started` before the body runs, at most once, `call.settled`
after it, and the result cut at `config.max_tool_result_bytes`. A write that was cut off by a
crash reads as `interrupted` on replay and is never repeated. A slot's `approval` and `approvers`
apply to remember and forget under their qualified names, and the approval card names the key.

**Principals.** The scope key and the tools use the principal of the turn, set when the turn is
staged. A message from someone other than the turn's requester never joins the turn: it becomes
a turn of its own, under its sender, so it reads and writes that sender's records. A turn
without a principal gets no tools and no recall from a `:principal` slot.

## Instructions

The system prompt is resolved again at every turn stage, so the first turn after a restart
or a deploy uses the edited files. In development, an edit to a Ruby file under `agent/` or to
`instructions.md` also reloads the agent. Two
composable sources under `agent/`:

- `instructions.md`: the static always-on prompt.
- `instructions.rb`: `Xeno.instructions do |context| … end`, resolved fresh at
  every turn stage with `context.session` and `context.principal`, the principal
  the turn runs as (the current_user use case; see Authorization). The block's
  return is appended after the markdown, separated by a blank line. Either file
  alone is sufficient; both compose.
  A block that raises at resolve time logs a warning and the turn proceeds on the
  static instructions: dynamic instructions can degrade, never brick. Keep the
  block fast: it runs on every turn.

An agent with skills (see authoring.md) also gets a paragraph at the end of the prompt that lists
each skill's name and description, and a built-in `load_skill` tool that returns a skill's
instructions or a file inside its folder. In development, an edit to a `.md` file under
`agent/skills/` reloads the agent.

## Compaction

Long transcripts are compacted **between turns** by summarize-and-replace:

- **Trigger**: after a message turn completes, when the last model call's persisted
  usage (`input_tokens + output_tokens` of the newest succeeded ledger entry) crosses
  `compaction_threshold` (default 0.9) × the model's context window. The window comes
  from the model registry; for models the registry doesn't know
  (`assume_model_exists`) set `config.compaction_context_window` or automatic
  compaction never triggers. `compaction_threshold = nil` disables auto entirely.
  Manual trigger: `POST /v1/sessions/:id/compact` (202; 409 if one is already
  queued) or the dev UI's "Compact transcript" button.
- **Execution**: compaction runs as a turn (`kind: "compaction"`) under a normal
  claim: it is exclusive by CAS, queues behind an active or parked turn via session
  ordering, heartbeats through the summary model call, and replays crash-safely (the
  applied result is recorded on the turn row; a replay past the commit is a no-op).
  It never appends a synthetic user message.
- **Shape**: the system prompt survives; the newest `compaction_tail_turns`
  (default 2) user-anchored turns survive verbatim (the cut lands on a user row, so
  tool calls are never separated from their results); everything earlier is
  summarized by a throwaway call to the active model and REPLACED; the summary is
  written into the earliest compacted row (id/created_at ordering both keep it in
  place) as a `[Conversation summary — …]` user row.
- **Caveats**: the summary call cuts each compacted row to
  `max_tool_result_bytes`, so one oversized row (stored before the cap, or a long user
  message) cannot stop a compaction; many large rows together can still stress the
  summarizer's own window. Compacted content is gone from the transcript; the events
  and action rows remain the audit trail.

Instrumentation spans: `xeno.turn`, `xeno.step`, `xeno.action`
(ActiveSupport::Notifications).

## Authorization

Authentication (the configured lambda) answers "who is this"; **ownership** answers
"whose session is this". The rule:

- A session belongs to the **principal stamped at create** (the lambda's return value
  for HTTP, the Slack sender for Slack, the app principal for schedules).
- Every session-scoped endpoint (`messages`, `inputs`, `cancel`, `compact`, `reset`,
  `stream`, `usage`)
  compares the caller's principal to the stored one; a mismatch is the same **404** as
  a nonexistent id: existence is not leaked.
- A lambda that returns bare `true` yields nil principals everywhere: **single-tenant
  mode**, every authenticated caller matches every session. Return a real identity to
  get per-principal isolation.
- **Turns run as their sender.** Every inbound message records who sent it (HTTP: the
  authenticated principal; Slack: the user, workspace and channel ids; the dev UI: its
  own principal; schedules: the app principal), and a turn runs as the principal of the
  message that started it. Tools read it as `principal`, approval and approvers lambdas
  as `ctx.principal`, dynamic instructions as `context.principal`. `session.principal`
  stays the owner and only decides who may act on the session over HTTP. Over HTTP the
  two are the same principal; in a shared Slack thread anyone may post, and each of
  their turns runs as them. Messages queued behind a turn fold into one next turn per
  run of messages from the same sender.
- **Approvals** answer to the requester, the principal of the turn that asked:
  `Xeno::Inputs` refuses an approval or denial from anyone else
  (`Xeno::ResponderRefused`; HTTP 403), whatever the door. Slack compares the user and
  workspace ids; everything else compares the whole principal, as ownership does. A
  tool's or connection's `approvers` lambda replaces it (the lambda alone decides, so the
  requester answers only if it says so), and a principal it allows may use `inputs` on a
  session it does not own. A turn with no principal skips the check.
  Questions take any answer.
- Development with no lambda configured uses a fallback dev principal that matches
  everything (development only, and only via the fallback; a configured lambda is
  always enforced). It is `{ "user" => "dev" }`, and the dev UI acts as the same principal.

Continuation tokens are compared timing-safely. Client-supplied tokens on create are
restricted to the reserved `http:` namespace: channel namespaces (`slack:…`) are
minted only by their channels, so a crafted token cannot hijack another channel's
thread.

## Channels

`Xeno::Channels` maps `session.channel` to a registered channel object with two
delivery hooks: `deliver_completion(session, content)` for each final answer (a turn
that a message joins after it answered delivers that answer first) and
`deliver_input_request(session, actions)` once a park commits. Delivery failures log and
move on: the durable truth is rows, and the event stream replays everything. A process that
dies before delivering an input request leaves a debt the reaper pays (see Parking).
