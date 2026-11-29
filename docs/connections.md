# Connections: remote tools over MCP

A connection declares a remote [MCP](https://modelcontextprotocol.io) server whose tools the
agent can discover and call. Authored tools stay the right choice for your own domain; they
call your models and policies directly. Connections are for capabilities that already live
behind an MCP server: an issue tracker, a docs index, an internal service.

## Declaring one

One file per connection under `agent/connections/`, named after the connection:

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

- `description` is **required** and model-facing: `connection_search` matches against it, so
  write it in the words the model would search for.
- `transport :http, url:` speaks Streamable HTTP (options: `timeout:`, the seconds to wait
  for each response, default 30, and `open_timeout:`, the seconds to open each TCP
  connection, default 10); `transport :stdio, command: [...]` spawns the server as a child of
  this process (options: `env:`, `inherit_env:`, `read_timeout:`, default 30 seconds). Both
  take `connect_timeout:`, the seconds the whole connect may take, handshake included
  (default 30).
  The child does not inherit this process's environment: it gets `HOME`, `LOGNAME`, `PATH`,
  `SHELL`, `TERM`, `USER`, `GEM_HOME` and `GEM_PATH`, plus whatever `env:` sets. Pass a
  token or proxy setting the server needs through `env:`, or set `inherit_env: true` to
  hand it the whole environment, secrets included.
- Exactly one of `allow`/`block` filters the remote surface by bare tool name. Prefer `allow`:
  the smallest surface that works is the safest. Omitting both exposes everything, and
  `xeno info` warns about it.
- A broken declaration (missing description, unknown transport, both lists) is a
  diagnostic in `xeno info` (`bin/rails xeno:info` in a mounted app), never a boot failure.

## Discovery, not dumping

Remote tools do not join the model's toolset. Declaring any connection adds exactly two
framework tools, however many connections and remote tools exist:

- `connection_search(query)`: returns matching tools with their qualified name, description,
  and parameter schema. Matching runs over tool names, tool descriptions, and your connection
  `description`. Every search emits a `connection.searched` event.
- `connection_call(tool, arguments)`: runs one discovered tool by its qualified name.

Qualified names are `<connection>__<tool>`, for example `linear__search_issues`. The boot check refuses
authored tools whose names would collide with a connection's namespace, and `connection_call`
refuses tools outside the admitted (`allow`/`block`) surface.

## Approvals

The connection's `approval` policy gates every call through it, per underlying tool, in the
authored-tool shape: `:always`, `:once`, `:never`, or a lambda. **The default is `:always`**:
remote tools are someone else's code; a connection opts into less.

The approval record and its events carry the qualified tool name and the model-authored
arguments, and the card shows both. With `:always`, what you approve is exactly what runs.

`:once` remembers the latest answer per qualified name for the rest of the session. An
approval lets later calls to that tool run without asking, whatever their arguments, and the
card says so. A denial replaces it, so the next call asks again; when several calls to the
tool wait at once, each needs its own answer and a denial among them wins. When different
arguments need separate decisions (another amount, another project), use `:always` or a lambda
that looks at the arguments.

A lambda receives the ApprovalContext (`session`, `turn`, `tool_name` (qualified),
`arguments`, `principal` (the turn's)) and may decide without a human:

```ruby
approval ->(ctx) do
  case
  when ctx.tool_name.end_with?("__delete_issue") then true      # park for a human
  when ctx.arguments["dry_run"]                  then :approve  # run without asking
  else :deny                                                    # settle as denied, no human
  end
end
```

`:approve`/`:deny` decide automatically; any other truthy return parks for a human, falsy
runs. These returns work in authored-tool approval lambdas too.

**Treat `ctx.arguments` as untrusted.** The schema belongs to the remote server, so read
nested fields defensively (`dig`, explicit casts): a malicious or buggy server can declare
one shape and the model can send another.

### Who may answer

Only the requester may approve or deny a call: the principal whose message started the turn
that asked for it. That holds on every door: Slack buttons, `POST /v1/sessions/:id/inputs`,
the dev UI, and a message on any channel that says approve or deny. In a shared Slack thread
each person's turns run as them, so a call one teammate's message led to is theirs to answer,
and another teammate's click is refused until you widen the rule. A turn without a principal
(single-tenant mode) takes an answer from anyone.

An `approvers` lambda replaces that rule: it alone decides who may answer, the requester included. It receives the ApprovalContext with the
`responder` set to whoever is answering, and runs for approvals and denials alike:

```ruby
Xeno.connection :billing do
  # ...
  approval :always
  approvers ->(ctx) { ctx.responder&.dig("user_id").in?(%w[U012AB3CD U045EF6GH]) }
end
```

Authored tools take the same macro (`approvers ->(ctx) { ... }` in the class body). Over
HTTP, a principal the policy allows may answer through the inputs endpoint even though the
session belongs to someone else; every other endpoint still answers 404.

## Auth

`headers { ... }` and `auth { ... }` (a bearer token) resolve fresh on every connection
attempt and live only in the transport, never persisted, never in an event payload, never
shown to the model. Source them from ENV or your credential store.

Interactive OAuth consent is not in this release; the `auth` block is the seam where it will
land.

## Durability

Nothing about a connection is serialized into session state. The client lives per process and
connects on first use; a parked session holds no connection at all, and a resume in a fresh
process re-discovers and reconnects on its own. `:stdio` children die with the process,
parking or killing a worker orphans nothing, and a connection attempt that fails closes the
child it started. A hung handshake fails after `connect_timeout`, though the SDK's handshake
asks twice.

The park → crash → resume arc holds for connection calls exactly as for authored tools: the
approval is a database row, and `tools/call` runs in whichever process resumes the turn. A
call that had started when its process died is not sent again, even an approved one; the
model reads that its outcome is unknown (see "Crashes during a tool call" in
[runtime.md](runtime.md)).

## Errors

Every failure (server down or unreachable, HTTP 401, unknown tool, arguments failing the
server's schema, a tool body raising server-side) becomes an error tool result the model can
read and recover from. It never crashes the turn. A call that never reached the server (a
stdio child that had died, an HTTP connection that would not open, a session the server had
dropped) retries once on a fresh connection before giving up.

A call that may have reached the server is never sent again, since that could run it twice.
When it times out, or the connection breaks before the answer arrives (an HTTP 5xx, or an
answer the client cannot read, counts the same), the call ends `interrupted`, as a call cut
off by a crash does: the model reads that it did not finish, may have partly run or still be
running, and to check before repeating it. A stdio server left that way is closed, so the
next call starts a fresh one instead of waiting behind the call it may still be running.

Calls through one stdio connection take turns, since they share one pipe to the server: a
call that arrives while another is in flight waits for it, up to
`read_timeout`. If the wait runs out, the call is not sent and the model reads that it was not
sent, so it may try again. Calls over HTTP each get their own request and run side by side.

Each connection connects on its own, so a slow server never holds up another connection's
discovery or calls. A connection that fails to connect or to list its tools is unavailable
for 30 seconds: until then `connection_search` reports it at once and `connection_call`
answers with the same error, without waiting on the server again. The next use after that
tries again.

Remote tools whose names break MCP's naming rule (`[A-Za-z0-9_.-]`, 1 to 128 characters) or
whose schemas fail JSON Schema meta-validation are skipped at discovery with a logged warning:
a foreign server's garbage must not become a provider 400 that fails your turn, or a line on
an approval card.

## Approval cards

Connection tools get a generic card: the qualified name with the first scalar arguments as
the label, the full arguments pretty-printed as the preview. Authored tools can do better:
see `Xeno::Tool.label`/`.preview`. Slack renders the label and preview as plain text, so
nothing a remote server or the model writes into them can format the card.

## Large results

There is deliberately no result-transform hook: a connection returns what the server returns,
up to a size cap. A result over `config.max_tool_result_bytes` (default 100 KB) is cut before
it is stored, ending with a note the model reads, and `connection_search` holds each
description to 2 KB and each parameter schema to 16 KB (see "Tool result size" in
[runtime.md](runtime.md)). When a remote tool floods the context, narrow it at the server, or
author a wrapper tool that stores the payload outside the model's context and projects the
fields you need; then `block` the original.

## Not yet

Planned but not in this release: interactive OAuth (park-for-consent), app-owned argument
injection (removing app-controlled fields from the model-facing schema and injecting them at
execution), and serving *this* agent as an MCP server.
