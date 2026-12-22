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

* Counted: a 2xx as soon as it reported usage, or once it ended properly. A
  Gemini answer has no closing event, so there only its usage counts.
* Given back: every other answer of the gateway, whatever its status or code;
  a gateway that cannot be reached; a stream that broke or just ended without
  usage; and core's own refusals after the guard. Nothing is charged for these,
  but for two rare cases the relay's moduledoc names.
* A request whose process died stays counted until its minute is over.

**Too many failed calls.** They have a limit of their own: 1000 in 5 minutes
(`max_failed`, `failed_window_s` 300), then the agent waits 3 minutes
(`failed_wait_s` 180). One failing Codex turn makes 30 calls in about 31 s, so
three people who write without a pause make 870 in 5 minutes and stay below it;
a loop makes 1000 in seconds. The wait ends by itself: nobody resumes it,
nothing is written to the agent's row, and the agent is not listed under "Paused
agents". Calls refused during it do not make it longer.

**Restarts and nodes.** The counts and the wait are in memory, per node. A
restart of core forgets them, and with two nodes each counts for itself. A pause
is in the database: it survives a restart and holds on every node.

**Paused before this change.** An agent that an outage paused stays paused. An
install admin opens Admin, "Agent usage", "Paused agents" and presses Resume, or
uses Resume on the line in chat. It is not undone automatically, because
`paused_reason` "requests" is also what a real loop leaves. Messages that got the
paused line are not sent again: people write again.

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

That is what Claude Code gets. Codex and a Gemini agent get an empty, finished
turn (HTTP 200) for every row, so they do not retry and burrow-cli posts nothing
beside core's line.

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

## Gemini (task 01a29ad3)

A model on the wire `gemini_generate_content` runs on the `openai_compatible`
harness (ADR 0063), its engine speaking Google's own API:

```
engine -> burrow-cli's bridge (brk_ key)
  -> core  POST /api/agents/llm/google/v1beta/models/<any>:streamGenerateContent?alt=sse
  -> usage gateway  <gw>/google/v1beta/models/<the agent's model>:streamGenerateContent?alt=sse
  -> Google
```

It is offered, and started, only with an agent host that lists `gemini_wire`.
The relay itself never asks the host: a host that is away for a moment must not
cut a running agent off.

In the model picker Google is a group of its own, after OpenAI. Its models show
no price, and the gateway's default model stays selected. The agent is shown by
its model's label, kept in `agent.metadata["usage"]["model_label"]` when it was
made (else the model's id), and never as an "OpenAI-compatible endpoint": it has
no endpoint its owner could look at or change. When its model cannot be reached
the page says "The model service can't be reached.", without the host's reason.

What a failure becomes. Whose message gets the line is the same rule as above,
from the tags in the request. The engine retries a 429 or a 5xx three times by
itself, any other 4xx never (measured, pi 1.7.0), so it is never shown a 5xx:

| What happened | Gateway requests | Engine gets | Person reads |
| --- | --- | --- | --- |
| a code from the table above | 1 (0 for core's own checks) | an empty, finished turn (200) | the system line for that cause |
| `provider_error`, `provider_status` 429 or 5xx | 3 (after 1 s and 3 s) | the empty turn | system line: the model service is down |
| any other `provider_error`; the gateway unreachable or silent; an unknown answer | 1, as it may have been billed | the empty turn | the same system line |
| 400 `invalid_request`, or Google's own 4xx about the request | 1 | 400 in core's words | the bridge's "I can't reach my model right now." |
| the stream breaks after its first byte | 1 per try by the engine, up to 4 | what arrived; it just ends | the bridge's line |

Limits, all in `PlatformWeb.GeminiRelayCall`: 610 s for the first byte, retries
included; 600 s between bytes after that; no retry once 60 s have passed. The
bridge waits 600 s for headers, and then the turn fails and the paid answer is
lost. The engine waits 630 s for a byte, and then sends, and pays for, the
request again. So core sends its 200 and headers after 540 s even when nothing
has come yet, and gives up before the engine does.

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
