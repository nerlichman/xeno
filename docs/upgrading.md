# Upgrading

## Upgrading from 0.0.x

These steps take an app on 0.0.2 to this release. An app on 0.0.1 moves to 0.0.2 first, which
needs a fresh database (see the 0.0.2 entry in the [CHANGELOG](../CHANGELOG.md)).

Sessions survive the upgrade: an idle session takes its next message, a session parked on an
approval or a question resumes when it is answered, and a message queued behind a parked turn
runs once that turn ends. `script/verify_upgrade.sh` in the gem's repository performs these
steps on a standalone app and a mounted app built from 0.0.2, and resumes a session in each of
those states.

### 1. Drain before you deploy

Stop sending work to the old version and let running turns finish, then stop every web and
worker process. Parked sessions need nothing: an approval or a question that waits is a row,
and the new version answers it. A turn cut off mid-step also resumes, but a tool call it had
started does not run again (see [What behaves differently](#what-behaves-differently)).

Do not run the two versions side by side. A worker still on 0.0.x would send RubyLLM's own
tool-call ids to the provider instead of the provider's.

### 2. Update the gems

xeno now runs on the released RubyLLM 2.2, so the git pin 0.0.x needed comes out. Remove the
`ruby_llm` line from your Gemfile, with the comment above it if `xeno new` wrote one:

```ruby
# RubyLLM v2 is unreleased and the published 1.16.0 gem is incompatible;
# xeno is built against this exact commit. Drop the pin at RubyLLM v2 GA.
gem "ruby_llm", github: "crmne/ruby_llm", ref: "be80b6f1"
```

Pin xeno to the release you are moving to, then update the two gems:

```ruby
gem "xeno", "~> 0.1.0"
```

```bash
bundle update xeno ruby_llm
```

xeno requires Rails 8.1.4.1 or newer; if Bundler says so, add `rails` to the update. The
dependencies admit only the minor releases xeno was tested on: `ruby_llm >= 2.2.3, < 2.3` and
`mcp >= 1.10, < 1.14`. A newer minor of either waits for a xeno release that admits it.

If your `AGENTS.md` or `CLAUDE.md` says never to unpin, bump or remove the `ruby_llm` git ref
(the 0.0.2 scaffold wrote that line, and its install generator suggested it), delete it: a
coding agent following it would put the pin back.

### 3. Migrate

Standalone apps migrate at boot, Active Storage included: skip to step 4.

Mounted apps copy the new migrations and run them:

```bash
bin/rails xeno:install:migrations
bin/rails active_storage:install   # unless the app already has Active Storage's tables
bin/rails db:migrate
```

The six new migrations:

- `rename_ruby_llm_usage_entries`: the per-attempt usage ledger becomes `ruby_llm_usages`.
- `add_raw_reasoning_to_xeno_messages`: the provider's own reasoning payload, kept for replay.
- `upgrade_ruby_llm_tables_to_2_2`: the columns and tables RubyLLM 2.2 reads and writes, and a
  usage check that accepts every operation it records. On Postgres the model registry's columns
  become `jsonb`.
- `add_principal_to_xeno_turns_and_pending_messages`: who sent each queued message and who each
  turn runs as. Existing rows get their session's principal, so the session's owner can still
  answer an approval parked before the upgrade.
- `add_turn_to_xeno_pending_messages`: ties a message that joined a running turn to that turn.
- `create_xeno_memories`: the table behind memory slots. Nothing reads it until an agent declares
  a slot in `agent/memory/`.

RubyLLM 2.2 loads message attachments with every transcript, so an app that loads Active Storage
needs its tables, even if no message has a file. An app created with `--skip-active-storage`
does not: it skips that command.

### 4. Rename hooks and stream consumers

Events have new names, and each item that runs and ends now ends with one `*.settled` event that
carries an `outcome`. The [CHANGELOG](../CHANGELOG.md) has the full old-to-new table; the ones
most code listens to:

| 0.0.x | now |
|---|---|
| `turn.completed`, `turn.failed`, `turn.cancelled` | `turn.settled` with `outcome` |
| `session.waiting` | `turn.paused` |
| `input.requested` | `interaction.opened` (`kind`: `approval` or `question`) |
| `actions.requested` | `call.requested`, one per call |
| `action.result`, `step.failed` | `call.settled` with `outcome` |
| `step.started`, `step.completed` | `model.started`, `model.settled` |
| `compaction.requested`, `compaction.completed` | `context.started`, `context.settled` |
| `session.completed`, `session.failed` | `session.ended` |

Rename each hook in `agent/hooks/`. A hook you miss never fires; `xeno info`
(`bin/rails xeno:info` in a mounted app) lists it, and the agent logs a warning when it loads.

Stream consumers change the same way, and keep a default branch for types and outcomes they do
not know. Events written before the upgrade keep their old names, so a consumer that replays a
session from its first event sees both.

### 5. Start the new version

Start every web and worker process on the new version at once.

### What behaves differently

These need no step, but your users will see them:

- **Approval words.** A message answers an approval only with one of its options, by id or label
  in any case (`approve`, `deny`) or by number (`1`, `2`). `yes`, `ok`, `y`, `no` and the emoji
  are ordinary messages now: from the person who asked, such a message withdraws the open
  approval (the call does not run) and the agent reads it in the same turn.
- **Steering joins the running turn.** A message from the person a turn runs for reaches the
  model at its next model call, in the same turn; nothing is cancelled. Before, it waited for
  the turn to end, and `steer: true` cancelled the turn. Send `steer: false` to make a message
  wait. Anyone else's message still waits and becomes a turn of its own.
- **Tool calls are at-most-once.** A tool call that had started when its process died does not
  run again on resume, approved or not: it ends `interrupted`, and the model reads that its
  outcome is unknown. Before, it ran again. Give irreversible tools a stable operation id, or
  have them check whether the work already happened.

The CHANGELOG lists the rest, among them the default model for an agent without a `model` line
and who may answer an approval.
