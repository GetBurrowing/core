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

## Refusals

| Gateway code / relay check | Harness gets | Chat cause |
| --- | --- | --- |
| `monthly_cap_reached` | 402 `billing_error` | `monthly_cap_reached` |
| `out_of_credits`, `insufficient_credits_for_estimate` | 402 `billing_error` | `out_of_credits` |
| `ai_usage_suspended`, `invalid_gateway_token`, credits off, unlinked | 403 `permission_error` | `agent_usage_off` |
| `price_not_configured` | 404 `not_found_error` | `price_not_configured` |
| `gateway_provider_unavailable` | 503 `api_error` | `gateway_provider_unavailable` |
| guard paused | 403 `permission_error` | `agent_paused` |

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
* Every person who addressed the agent (a DM, a mention, a reply) gets a line
  under their own message, however soon after another. Messages nobody
  addressed to it, and messages written by agents, share at most one line per
  agent per `REPLY_FAILURE_NOTICE_DEDUPE_S` (300 s).
* A message is not told once the agent has posted in its space after a call
  carried it, or has reacted to it.
* When an engine compacts its conversation in the middle of a turn and the tag
  is lost, the message is left to the no-reply watchdog.

`scripts/credits-refusal-lines-e2e.sh` runs the whole path, post to line,
against a stub gateway.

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
