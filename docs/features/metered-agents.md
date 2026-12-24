# Metered native agents

Task 01a22e24 (credits step 3), stage 3. A hosted install whose Burrow Cloud
agent credits are on can run a native Claude Code agent on those credits,
without anyone pasting an Anthropic key.

## How a call travels

```
Claude Code (agent, ANTHROPIC_BASE_URL=<core>/api/agents/llm, brk_ key)
  -> core  PlatformWeb.AgentLlmRelayController   (key, pause, usage-off, guard, model pin)
  -> Burrow Cloud usage gateway  <gw>/anthropic/v1/messages   (bgw_ token, x-burrow-agent-ref)
  -> Anthropic
```

* `Platform.Hosting.AgentUsage.metered_available?/0` is true only when the
  install is linked to Burrow Cloud, agent credits are on, a gateway token is
  held and usage is not suspended. A self-hosted or team install answers false
  with no HTTP request.
* `NativeAgents.create/3` with `usage: :metered, model: id` records
  `agent.metadata["usage"]` and mints the agent's relay key.
* `NativeLogin.start_env/1` gives a metered agent `ANTHROPIC_BASE_URL`,
  `ANTHROPIC_API_KEY` (a `brk_` key minted fresh at every start),
  `ENABLE_TOOL_SEARCH=true`, `CLAUDE_CODE_MAX_OUTPUT_TOKENS` (the most output
  one request may ask for, which depends on the model:
  `NativeLogin.claude_max_output_tokens/1`), the picked model under `ANTHROPIC_MODEL`,
  `ANTHROPIC_SMALL_FAST_MODEL` and one `ANTHROPIC_DEFAULT_<ALIAS>_MODEL` for
  each of `OPUS`, `SONNET`, `HAIKU` and `FABLE`, and nothing else.
* The relay rewrites the request's `model` to the agent's chosen model, so
  cost is pinned to what the picker showed.

## Token rule

The `bgw_` token is never exposed through any Burrow surface; if an agent
with root takes it, spend is bounded by the per-install monthly limit.

Hosted agents have `%burrow-agents NOPASSWD:ALL` (research 01a22e44); a root
agent can read the install's bgw_ or imitate the relay; the per-install
monthly limit bounds spend.

In this stage core is the install's relay, and the gateway route is bound to
it. Nothing more is claimed: a metered agent holds only its own `brk_` key,
stored as a sha256 in the Vault (scope `{:agent, id}`, slug `llm-relay-key`).

## Guard

`Platform.Hosting.AgentGuard` pauses an agent that spends more than
`max_millicredits` (5000) in `window_s` (600) or makes more than
`max_requests_per_min` (60) relay calls in a minute. Spend is approximated
from the streamed usage at the gateway's marked-up model prices; the gateway
ledger stays the truth. A paused agent's calls are refused before any
gateway call. `AgentGuard.resume/2` (install admins) clears it. It is a
runaway-loop guard, not a security bound.

**Which calls count** (task 01a29bff). A call counts from its start, so calls
still running count too, and long ones cannot slip past the limit. It is given
back when it cost nothing:

* Counted: a 2xx as soon as it reported usage, or once it ended properly.
* Counted too: a call the agent's engine abandons after core has sent it on. The
  gateway finishes the answer and charges for it.
* Given back: every other answer of the gateway, whatever its status or code;
  a gateway that cannot be reached; a call that found no free connection to it
  (see below); a stream that broke or just ended without usage; an upload the
  engine broke off before core had all of it; and core's own refusals after the
  guard. Nothing is charged for these, but for the rare cases the relay's
  moduledoc names.
* A request whose process was killed stays counted until its minute is over.

**One row per charge** (task 01a29e90). The guard keeps every charge as a row of
its own and adds them up when a call ends, so calls that end at the same moment
all count toward the spend. Rows older than `window_s` are deleted.

**Too many failed calls.** They have a limit of their own: 1000 in 5 minutes
(`max_failed`, `failed_window_s` 300), then the agent waits 3 minutes
(`failed_wait_s` 180). One failing Codex turn makes 30 calls in about 31 s, so
three people who write without a pause make 870 in 5 minutes and stay below it;
a loop makes 1000 in seconds. The wait ends by itself: nobody resumes it,
nothing is written to the agent's row, and the agent is not listed under "Paused
agents". Calls refused during it do not make it longer.

**A call that gets no answer** (task 01a29e21). A gateway or a provider can take a
call and never answer it, or send nothing but keep-alives. Core then gives the call up
and tells everyone who waits.

| What | How long | Who decides |
| --- | --- | --- |
| A streamed call, until its answer begins, at the gateway | 240 s, or another number for a provider or a model | the gateway; it says so as `answer_start_ms` in its model list |
| The same in core | the gateway's number + 20 s, at least 80 s and at most 280 s | `PlatformWeb.AgentLlmRelayPool` |
| Without `answer_start_ms` (an older gateway) | 260 s | the same |
| Between two pieces of an answer that has begun | 600 s | the relay |
| A call that is not streamed | 600 s: its first byte is its end | the relay |
| A token count | 45 s (30 s at the gateway) | the relay |

* **What begins an answer:** the first model output or usage. Headers, blank lines,
  comments, `event:`, `id:` and `retry:` lines do not, and neither does `data:` that
  says `ping`, `keepalive`, `response.created`, `response.queued` or
  `response.in_progress` (`PlatformWeb.AgentLlmAnswerStart`; the gateway has the same
  rule and the same examples).
* **The number is changed at the gateway** and needs no core release: core reads it
  from the model list it keeps for 5 minutes, and never asks for it on a call. The
  gateway must give up first, since it then frees what it reserved for the call and
  charges nothing.
* **Not more than 260 s at the gateway, for any model.** Codex and Claude Code end a
  silent stream by themselves after 300 s and send the call again (measured). So core
  gives up after 280 s whatever the gateway says. With more than 260 s there, core would hang up first, and the
  reserved credits would be freed later. Core does not enforce this at the gateway.
* **The wait.** After such a call the agent waits the same 3 minutes as above, as soon
  as one more try could not end within 5 minutes of the first one's start: after one
  call of 240 or 260 s, after two of 120 s. The next try, and the first call for every
  message that queued behind it, is refused at once with the line "the model service
  is down". The wait ends by itself, and nobody resumes anything.
* The call costs nothing, in core's count neither, and counts as a failed one, not
  toward the 60.
* Whoever ended the call, it counts alike: core's limit, the gateway's own, or a
  stream of keep-alives that ended. Not counted: errors within 5 s, refusals of the
  request or of our account, a full pool, token counts, and calls whose engine had
  gone. An answer to any other call of the agent means that the service works: a call
  that was waiting meanwhile does not make the agent wait, but the next one does.

**Measured** on 24 December 2026 with `scripts/agent-guard-outage-e2e.sh`, Codex 0.162.0
and Claude Code 2.1.354, at the real limits, with a gateway that says nothing about its
own limit. Three people write at once, the first again 10 s later. Before and after this task,
from the first message to the lines under all four messages:

| The gateway | Engine | Before | After |
| --- | --- | --- | --- |
| takes the call and sends nothing | Codex | one line after 30 min, the others none after 33 min | 274 to 277 s |
| the same | Claude Code | not measured | 262 to 263 s |
| sends comments for ever | Codex | not measured | 274 to 276 s |
| says "accepted", then nothing | Codex | not measured | 276 to 280 s |
| never lets a connection be made | Codex | 5 min 34 s, and 10 min 52 s for a second message | 309 to 321 s |

* With a gateway that gives up itself the times are 255 to 257 s for Codex, both when it
  does so after 240 s and after 120 s (then the second try ends in the wait).
* A first event after 230 s, and a pause of 280 s in the middle of an answer, arrive with
  both engines, from one request and with no line.
* One call that hangs while the agent answers somebody else does not make it wait. The
  call is given up after 260 s, and the engine's next try is answered.
* Both engines end a stream themselves after 300 s without a byte, begun or not, and send
  the call again. A keep-alive event every 10 s keeps them from it.

Known limits:

* An answer that began and then pauses: after 300 s without a byte both engines end the
  stream and send the call again, Codex streamed, Claude Code not. Core does not see
  that, and reads the first answer to its end, so both may be charged. When no answer
  comes at all, the no-reply watchdog tells everyone who waits after 30 minutes.
* A restart of core forgets the wait, and with two nodes each has its own.
* One call without an answer makes the agent refuse for 3 minutes, also in
  conversations where the service might have answered.
* Gemini agents: not covered yet, and not measured.
* In core's log: `[agent_llm_relay] no answer began`, with how long it took and
  whether keep-alives had come.

**Connections to the gateway** (task 01a29e90, `PlatformWeb.AgentLlmRelayPool`).
The agents' model calls share 50 connections. A call holds one until its whole
answer has streamed, and waits 5 seconds for a free one. Without one it ends like
a call to a gateway that cannot be reached: the engine gets a 502, and the call
counts as a failed one, not toward the 60.

* 50 is about 25 agents with two calls each at the same moment. More would not
  help: the gateway's own limit on connections to a model provider is shared by
  all installs.
* 5 seconds, because connections come free often, and because engines try again by
  themselves. A longer wait would hold calls whose engine has gone.
  A call waits in turns of 1 second, since the pool does not offer the place of a call
  that was given up to one that already waits. While the pool stays full, newer calls
  can overtake a waiting one, which is then refused after its 5 seconds.
* Meeting transcription, the balance and the model list do not use these
  connections, so busy agents cannot block them.
* A full pool is one warning a minute in core's log, `[agent_llm_relay] pool full`.
  It names no agent, as it is about all of them. If it comes back, look for the
  agents that hold many or long calls, and stop or spread their work.

**Restarts and nodes.** The counts and the wait are in memory, per node. A
restart of core forgets them, and with two nodes each counts for itself. A pause
is in the database: it survives a restart and holds on every node.

**Paused before this change.** An agent that an outage paused stays paused. An
install admin opens Admin, "Agent usage", "Paused agents" and presses Resume, or
uses Resume on the line in chat. It is not undone automatically, because
`paused_reason` "requests" is also what a real loop leaves. Messages that got the
paused line are not sent again: people write again.

**Checking it.** `scripts/agent-guard-outage-e2e.sh` drives all of this with the
real engines. Run it again when an engine, Req or Finch changes: how often engines
retry sets the limits, and core knows a full pool by Finch's text.

## Refusals

| Gateway code / relay check | Harness gets | Chat cause |
| --- | --- | --- |
| `monthly_cap_reached` | 402 `billing_error` | `monthly_cap_reached` |
| `out_of_credits`, `insufficient_credits_for_estimate` | 402 `billing_error` | `out_of_credits` |
| `ai_usage_suspended`, `invalid_gateway_token`, credits off, unlinked | 403 `permission_error` | `agent_usage_off` |
| `price_not_configured` | 404 `not_found_error` | `price_not_configured` |
| `gateway_provider_unavailable` | 503 `api_error` | `gateway_provider_unavailable` |
| guard paused | 403 `permission_error` | `agent_paused` |
| waiting after too many failed calls, or one without an answer | the last call's own refusal from this table, else 503 `api_error` | the same code's, else `gateway_provider_unavailable` |

That is what Claude Code gets, always with `x-should-retry: false`: the line is
posted at the first try, so no later one may answer after it. Codex gets an empty, finished turn (HTTP 200) for
every row, so it does not retry and burrow-cli posts nothing beside core's line.

`reload_card_declined` is a notice only, never a refusal.

Each refusal posts one system line under every message the call belongs to
(`ReplyFailure.notify_refused/4`, task 01a29c15). No message is re-sent.

* The call belongs to the messages whose `<channel ... message_id="...">` tags
  its body carries and that still wait for this agent. The rule is the same on
  every route. A call that carries none is the agent's own work and tells
  nobody.
* A paused agent, or usage switched off, is refused before the body is read.
  Then every message waiting for the agent is told, since none of its calls can
  succeed until someone acts.
* A waiting agent's request is read, and only the messages it carries are told:
  "<Agent> can't reply right now: the model service is down.", or the line of the
  code its calls were refused with. A message queued behind it is answered if the
  wait is over by then.
* Every person who addressed the agent (a DM, a mention, a reply) gets a line
  under their own message, however soon after another. Messages nobody
  addressed to it, and messages written by agents, share at most one line per
  agent per `REPLY_FAILURE_NOTICE_DEDUPE_S` (300 s).
* A message is not told once the agent has posted in its space after a call
  carried it, or has reacted to it.
* When an engine compacts its conversation in the middle of a turn and the tag
  is lost, the message is left to the no-reply watchdog.
* A gateway that takes the call and never answers: see "A call that gets no answer"
  above. The watchdog tells every person who waits, not only the first.

### Failed calls (task 01a29c1b)

A refusal is Burrow's word. A FAILED call is anything else that goes wrong: the
gateway cannot be reached, a provider answers with an error, or an answer breaks
off. Then a person reads one of two existing lines under their message:

* "<Agent> can't reply right now: the model service is down." (or "<Provider>'s
  model service", when the gateway names it): for an unreachable gateway, for
  `provider_error` whatever its status, and for a provider's own 401, 402, 403,
  408, 409, 429 or 5xx. A provider's 402 is about Burrow's account there. It
  never reads as this install being out of credits.
* "Something went wrong before <Agent> could reply.": for a provider's own 400,
  404, 413 or 422, and for an answer that broke off. One that never began reads as
  the service being down.

The provider's own words reach neither the chat, nor the line's metadata, nor
core's log.

**When it comes.** Claude Code tries again by itself, so a line at the first
failure could stand above an answer. Measured on Claude Code 2.1.354 in the
session our agents use: 11 tries over about 3 minutes for a 401, 429 or 5xx, at
most 40 s apart; four at once for a 400; one for a 402 or 403. It stops at once on
an answer with `x-should-retry: false`. So core's relay ends the tries itself
(`Platform.Chat.ReplyFailure.FailedCalls`), and posts the line at that moment:

| What the provider or gateway says | The line comes |
| --- | --- |
| 401, 402, 403: our key or account | at the first try |
| 408, 409, 429, 5xx, unreachable | with the first try that fails 60 s or more after the outage began for this agent; or 60 s after the last try, if no more come |
| a 200 that breaks off | 60 s after the last try: no header can follow the first bytes |
| 400 and any other 4xx | 5 s after the last try: Claude Code changes the request and may succeed |

* The minute belongs to the agent, not to the message. Messages that waited in
  Claude Code's queue go out together when the failing turn ends, and get their
  line at once. It begins with a failure of the service, never with a 400, and is
  over after a success or a quiet minute.
* The header goes only on the call that ends a turn somebody waits for. The
  agent's own work keeps all its tries and gets no line. One exception: a 401, 402
  or 403 from the provider always carries it, since no retry repairs our account.
  Claude Code gets those three as a 502, because after a 401 its screen reads
  "Please run /login" and the agent would be taken for one that must sign in.
* Only calls with `tools` count. Claude Code's side requests (session titles) fail
  on their own schedule.
* Codex: core posts no line for a failed call. burrow-cli posts one itself, as the
  agent, when the turn fails (since 0.33.0). A second one from core would be too
  many.
* The times are `config :platform, :reply_failure_engine_retry`.
* Once a message has its line, "<Agent> is busy" is not said again because of it.
  A message whose line was held back by the notice window still reads busy.

**Known limits.** An unrelated post by the agent in the same space, after the
model was given the message, still counts as the answer and hides a later
failure. A message whose tag was lost in a compaction is left to the no-reply
watchdog. If a future Claude Code ignores the header, an answer could follow the
line: run cases 8 and 9 of the script below when the Claude Code or Codex pin
changes.

`scripts/credits-refusal-lines-e2e.sh` runs the whole path, post to line,
against a stub gateway; its cases 8 and 9 with the real Claude Code and Codex.
`scripts/agent-guard-outage-e2e.sh` does it for an
outage, with the real Codex, Claude Code and burrow-cli. Run it again when one of
their versions in `services/agent-host/versions.env` changes: the limit's size and
what people read rest on how those retry and what they post.

## Limit notices

`Platform.Hosting.UsageNotices` reads `/balance` `used_pct` at most once a
minute after relay calls (and after link polls once wired to step 2) and
pushes each install admin one notice on the first crossing of 50% and of 90%
in a period. Markers are rows in `agent_usage_notices`, not Vault entries.

## Wiring to step 2

The link and the gateway token are read through ONE seam,
`Platform.Hosting.AgentUsage.Gateway` (`config :platform,
Platform.Hosting.AgentUsage, gateway: ...`), whose production implementation
`Gateway.Live` delegates to step 2's `Platform.Hosting.CloudLink` (linked?)
and `Platform.Hosting.GatewayRoute` (entitlement, the held `bgw_`, refusals).
No second token store or link client exists. `CloudLink` calls
`UsageNotices.maybe_check/0` after each poll that leaves a token held.
