# Configuration reference

Every knob on `Xeno.configure`. Standalone apps configure in `agent/agent.rb`;
mounted apps use `config/initializers/xeno.rb`. The mechanics behind these knobs
— claims, heartbeats, budget and compaction semantics — are documented in
[runtime.md](runtime.md).

```ruby
Xeno.configure do |config|
  config.max_steps = 20
  config.turn_stale_after = 5.minutes
end
```

## The turn loop

| Setting | Default | Meaning |
|---|---|---|
| `max_steps` | `20` | Per-turn model-call budget. |
| `max_turn_attempts` | `5` | Attempts before a turn is declared poison and fails. |
| `turn_stale_after` | `5.minutes` | A running turn with an older heartbeat is presumed dead and reclaimable. |
| `heartbeat_interval` | a quarter of `turn_stale_after` | Heartbeat cadence during model calls and tool bodies. |

## Tool results

| Setting | Default | Meaning |
|---|---|---|
| `max_tool_result_bytes` | `100.kilobytes` | The most bytes one tool or connection result keeps in the transcript. A longer result keeps its start and ends with a note the model reads; compaction cuts each row it summarizes to the same size. `nil`: unlimited. |

`connection_search` also holds each hit's description to 2 KB and its parameter schema
to 16 KB, and drops its lowest-ranked hits to stay under the limit.

## Budgets

| Setting | Default | Meaning |
|---|---|---|
| `max_input_tokens_per_session` | `nil` (unlimited) | Per-session input-token budget. |
| `max_output_tokens_per_session` | `nil` (unlimited) | Per-session output-token budget. |

Per-agent override in `agent.rb`: `limits input_tokens:, output_tokens:`
(`false` disables an axis).

## Compaction

| Setting | Default | Meaning |
|---|---|---|
| `compaction_threshold` | `0.9` | Fraction of the context window that triggers automatic compaction. `nil`/`false` disables it; manual stays available. |
| `compaction_context_window` | `nil` | Fallback window (tokens) for models the registry doesn't know. `nil`: automatic compaction never triggers for them. |
| `compaction_tail_turns` | `2` | Recent turns kept verbatim through a compaction. |

## Attachments

| Setting | Default | Meaning |
|---|---|---|
| `max_attachment_bytes` | `10.megabytes` | Per-file size cap on inbound attachments. `nil`: unlimited. |
| `attachment_content_types` | images, pdf, text, audio | Allow list of MIME types (`"image/*"` prefix globs work). `nil`: any type. |
| `max_attachments_per_message` | `10` | How many files one message may carry. `nil`: no limit. |

The caps are checked before a byte is stored, and a rejected HTTP request keeps none of
its files. Slack shares are checked against Slack's metadata before the download and
against the bytes while they stream in, so a missing or understated size never buffers
more than the cap; extra files past the count are skipped, and so is a file hosted
anywhere but Slack (the bot token is sent to Slack's own hosts only).

## HTTP and streaming

| Setting | Default | Meaning |
|---|---|---|
| `authenticate` | `nil` | Fail-closed auth lambda: falsy return is a 401, truthy becomes the request principal. |
| `stream_poll_interval` | `0.25` | Seconds between event-stream polls. |
| `stream_catch_up_batch` | `500` | Max events per poll; bounds catch-up reads on long sessions. |
| `stream_max_duration` | `nil` | Hard cap (seconds) on one stream connection. `nil`: until the session ends. |
| `stream_shutdown_check` | `nil` | Lambda: "is the server shutting down?" — open streams close when true. `nil` detects Puma's graceful stop. |

## Deploys

| Setting | Default | Meaning |
|---|---|---|
| `stopping_check` | `nil` | Lambda: "is the worker shutting down?" — probed between steps; a true return releases the claim and re-enqueues. `nil` asks the queue adapter. |

## Standalone concurrency

Standalone mode (`xeno server`) runs Solid Queue inside the one Puma process and
writes its worker config to `storage/queue.yml` at boot, so the turn ceiling is
visible and tunable instead of Solid Queue's silent default of 3 threads:

| Env var | Default | Meaning |
|---|---|---|
| `XENO_TURN_CONCURRENCY` | `10` | How many turns run at once (Solid Queue worker threads). A value that is not a whole number falls back to 10 and one below 1 becomes 1, each with a warning at boot. |
| `RAILS_MAX_THREADS` | `5` | Puma web threads. |

The SQLite connection pool is sized to match automatically: two connections per
concurrent turn (the job thread and its heartbeat beater), one per web thread,
plus headroom for Solid Queue's own machinery.

An app that ships its own `config/queue.yml`, or sets `SOLID_QUEUE_CONFIG`,
keeps full control — the gem then writes nothing.

### Fiber workers (opt-in, high fan-out)

Solid Queue 1.7 can run executions as fibers on one reactor thread, and nothing
in the turn path blocks the reactor — hundreds of parked-on-IO turns cost one
thread. It changes execution-state isolation for the whole app, so it stays
opt-in. Three steps:

1. Add `gem "async"` to the Gemfile.
2. Ship a `config/queue.yml` with `fibers:` instead of `threads:`:

   ```yaml
   development:
     workers:
       - queues: "*"
         fibers: 48
     dispatchers:
       - polling_interval: 1
   ```

3. Set the isolation level in `config.ru`, before requiring xeno:

   ```ruby
   ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
   ```

Solid Queue validates the isolation level at supervisor start, so a missing
step 3 fails loudly rather than corrupting anything.
