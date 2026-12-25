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
* A metered agent can't search the web: the providers' search is billed per
  search, which credits do not cover. Its instructions file and the connection to
  Burrow's tools tell it so, and Claude Code's WebSearch is denied
  (`Platform.Agents.CreditsWeb`). None of this is stored, so it is gone at the
  next start after the agent leaves credits. Opening a page by its address works:
  the agent's own machine fetches it (WebFetch, or `curl`), and WebFetch's summary
  is an ordinary model call through the relay.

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
gateway call. It is a runaway-loop guard, not a security bound.

**The pause ends by itself** (task 01a2ad97, `Platform.Hosting.AgentPause`). The
first one lasts 10 minutes. One that comes within an hour after it ended lasts 60,
and the next within an hour after that lasts until an install admin resumes the
agent, who gets one notification for it. After an hour without a pause, or an
admin's Resume, it starts at the first step again. So a loop makes at most three
times the limit before somebody has to act. An admin can end any pause early.

* What a person writes meanwhile is kept, not delivered, and each chat reads once
  that the agent takes a break and when it goes on (`Platform.Chat.PausedAgent`).
* Afterwards the agent is told to go on with the turns that were cut short, also
  with work nobody wrote about, and then gets the kept messages, oldest first.
* The router's alarms that an agent doesn't react (no ack, safety net) stand still
  during a pause, and give it 5 minutes afterwards.
* The end is a time in the agent's row, the same for every node. The log says
  whether calls (`requests`) or credits (`spend`) led to the pause; people read
  neither.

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
* Meeting transcription, the balance and the model list do not use these
  connections, so busy agents cannot block them.
* A full pool is one warning a minute in core's log, `[agent_llm_relay] pool full`.
  It names no agent, as it is about all of them. If it comes back, look for the
  agents that hold many or long calls, and stop or spread their work.

**Restarts and nodes.** The counts and the wait are in memory, per node. A
restart of core forgets them, and with two nodes each counts for itself. A pause,
its step and the messages kept for it are in the database: they survive a restart
and hold on every node.

**Paused before pauses ended by themselves.** Such an agent stays paused until an
install admin opens Admin, "Agent usage", "Paused agents" and presses Resume, or
uses Resume on the line in chat. Messages that got the old line are not sent again:
people write again.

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
| waiting after too many failed calls | the last call's own refusal from this table, else 503 `api_error`; always with `x-should-retry: false` | the same code's, else `gateway_provider_unavailable` |

That is what Claude Code gets. Codex gets an empty, finished turn (HTTP 200) for
every row, so it does not retry and burrow-cli posts nothing beside core's line.

`reload_card_declined` is a notice only, never a refusal.

Each refusal posts one system line under every message the call belongs to
(`ReplyFailure.notify_refused/4`, task 01a29c15). No message is re-sent.

* The call belongs to the messages whose `<channel ... message_id="...">` tags
  its body carries and that still wait for this agent. The rule is the same on
  every route. A call that carries none is the agent's own work and tells
  nobody.
* Usage switched off is refused before the body is read. Then every message
  waiting for the agent is told, since none of its calls can succeed until someone
  acts.
* A paused agent's messages wait for the end of the pause, with one line for each
  chat (see "The pause ends by itself").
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
* A gateway that hangs instead of refusing keeps a Codex user waiting (measured
  2026-12-22, Codex 0.162.0). No connection is made: 5 min 34 s to the line, and
  10 min 52 s for a second message in the same DM. It takes every request and
  never answers: 30 min, until the no-reply watchdog posts "Something went wrong
  before <Agent> could reply." under one message; a second person had read nothing
  after 35. Core waits 600 s for each try.

`scripts/credits-refusal-lines-e2e.sh` runs the whole path, post to line,
against a stub gateway. `scripts/agent-guard-outage-e2e.sh` does it for an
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
