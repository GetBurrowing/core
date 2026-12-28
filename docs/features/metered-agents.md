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
gateway call. `AgentGuard.resume/2` (install admins) clears it. It is a
runaway-loop guard, not a security bound.

**Which calls count** (task 01a29bff). A call counts from its start, so calls
still running count too, and long ones cannot slip past the limit. It is given
back when it cost nothing:

* Counted: a 2xx as soon as it reported usage, or once it ended properly.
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
| waiting after too many failed calls | the last call's own refusal from this table, else 503 `api_error` | the same code's, else `gateway_provider_unavailable` |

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
  carried it, or has reacted to it, unless the answer was only begun (below).
* When an engine compacts its conversation in the middle of a turn and the tag
  is lost, the message is left to the no-reply watchdog.
* A gateway that hangs instead of refusing keeps a Codex user waiting (measured
  2026-12-22, Codex 0.162.0). No connection is made: 5 min 34 s to the line, and
  10 min 52 s for a second message in the same DM. It takes every request and
  never answers: 30 min, until the no-reply watchdog posts "Something went wrong
  before <Agent> could reply." under one message; a second person had read nothing
  after 35. Core waits 600 s for each try.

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
  404, 413 or 422, and for an answer that broke off.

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
  many. It is one line per turn: two people whose messages share a turn read it
  once.
* The times are `config :platform, :reply_failure_engine_retry`.
* Once a message has its line, "<Agent> is busy" is not said again because of it.
  A message whose line was held back by the notice window still reads busy.

**Known limits.** An unrelated post by the agent in the same space, after the
model was given the message, still counts as the answer and hides a later
failure. A message whose tag was lost in a compaction is left to the no-reply
watchdog. If a future Claude Code ignores the header, an answer could follow the
line: run cases 8, 9, 14 and 15 of the script below when the Claude Code or Codex pin
changes.

### Answers that were cut off (task 01a29e0c)

A call can succeed and still leave a person without an answer: the model ran out
of room before it finished. When Claude Code has given up on such a turn,
everyone the turn was for reads one line under their own message:

"<Agent> ran out of room before finishing an answer. Try asking for one part at a
time."

There is no button and no hint about who can fix it, because nothing is broken.
"Is busy" goes away with it, and it is spoken as it stands on a voice turn. Each
cut answer was charged, so each counts for the guard.

**When it comes.** Measured on Claude Code 2.1.354 in the session our agents use:
it asks again within 0.1 s of a cut answer (within 1.7 s on a machine with all its
cores busy), and stops after 4 of them. The sign core goes by is a cut answer with
no tool call in it, and then no newer call that carries the message for 10 s
(`cut_ms`). It does not count to four: a compaction can come in between, and the
number belongs to one version. If Claude Code recovers, nobody reads a line.

* Two people waiting on the same turn each get the line.
* A message that arrives in the middle waits until the turn is over, and then goes
  out in a request of its own that still carries the earlier tag. At that moment the
  first person gets the line. The second gets an answer, or a line of their own.
* A cut file write isn't counted here. Claude Code goes on with the turn. It has a
  limit of its own: the next section.
* Codex and Gemini: no line from core. Their bridges post one themselves.

**Known limits.**

* An "On it" that was the last thing the agent did counts as a reply: if it then ran
  out of room, there is no line. If it used a tool after that post, the answer was
  only begun (below), and the person reads this one line, not "couldn't finish
  replying". That is the same rule as for every other failure.
* When a turn gives up while a background helper still runs, Claude Code wakes up
  once that one ends, and may answer after the line.
* When a compaction loses the message's tag, or the agent's own queued work starts
  right after the turn, the message is left to the no-reply watchdog.
* Four long answers can take more than the watchdog's 30 minutes. Then its line,
  "Something went wrong before <Agent> could reply.", comes first and is the only
  one.

### Turns that core ends itself (task 01a29e24)

Every answer is charged, a cut one too. So core's relay bounds how many of them one
message can cause on the Claude route (`Platform.Hosting.CutAnswerLimit`):

* **6 in a row**, or
* **20 for one message**, with good answers between them or not.

Then the engine's next request gets a short, normal answer from core itself. It
ends the turn, reaches no gateway and is free, also for the guard. Everyone the turn
was for reads the line above, once, whichever of the two rules comes first, also when
a compaction dropped the tag of their message in between. Core remembers the newest
50 messages for this, and tells only people whose message still has no answer. The
text of core's answer is for the agent alone: it stays in its conversation as its
own last words ("Long content goes in several smaller parts, one call each.") and
never appears in chat.

**What counts.** An answer is cut when it stopped at the output limit or for lack of
context, with a tool call in it or without. A GOOD answer is one that ended by
itself. One with a tool call starts the 6 again, because the work goes on; the 20
only start again with a new message. A good answer without a tool call changes
nothing: it is the end of the turn, or a compaction's. A long file written in several
calls is a row of good answers. A stream that broke counts toward the 6 and not
toward the 20, and never ends a turn by itself.

**Why 6 and 20.** In 160,442 answers of ordinary work none was cut, and of the few
long ones no two came in a row. A model changes its approach after one or two cut
answers, and Claude Code itself then allows three more before a good one. That row
is 5 and must still arrive. The 20 are far above what a long healthy job needs. The
numbers are `config :platform, Platform.Hosting.CutAnswerLimit, max: 6, max_total: 20`.

**A compaction is never answered by core.** Claude Code would take the text for its
summary and lose the conversation. Its request goes to the gateway, and the turn is
ended with the request after it. So only a request that brings a tool's result is
ended. At 12 in a row any request is, with a 503 that Claude Code does not retry.

* A sub-agent has a count of its own. When it is ended, the main agent goes on, and
  nobody reads a line for it.
* The agent's own work is ended in the same way, without a line.
* Gemini stops such a turn by itself after a few tries, and its bridge posts the line.
  Core does not count there. For Codex see the next section.

**Known limits.**

* A turn that would have recovered after more than five cut answers in a row now ends
  with the line.
* A long job is never stopped for its length, but it is at 20 cut answers.
* An agent that works for itself gets no new message, so its counts run on from one
  turn into the next until an hour has passed without a call. A turn can then end
  after fewer cut answers than its own.
* A main agent that starts one sub-agent after another: each has its own 6. The
  guard and the monthly limit are the bound.
* A restart of core forgets the counts, and with two nodes each counts for itself:
  at most as many again. A restart also forgets who is waiting, so that turn may end
  without a line.
* The engine's next request can overtake the count: then it is one call more.

### A cut answer on Codex (task 01a2ad97-697c)

Codex takes an answer that ended with `response.incomplete` for a broken stream and
sends the same request again, six times in all. Each one is charged, and a tool call
that was finished before the cut runs each time. So for the reason
`max_output_tokens`, and no other, core's relay gives the answer a proper end
(`Platform.Hosting.CodexAnswer`):

* **Cut in the thinking, in a text or in a tool call:** the turn is over after that one
  answer. Whoever waits reads the line above. Text that was written stays in the
  conversation, half a tool call is dropped and never runs, and a short note, as the
  agent's own last words, says why it stopped.
* **A whole tool call before the cut:** it runs once and Codex goes on. The 6 and the
  20 above bound that, for each conversation (one per space).
* **Reasoning whose item was cut away** is left out of every later request, since a
  provider can refuse it without the item it belonged to.
* **A compaction** is not changed: Codex would take the note for the summary. It fails
  after three tries, and the bridge posts its line.

An agent with its own sign-in doesn't use the relay, so Codex's six tries stay there.

### Checking it

`scripts/credits-refusal-lines-e2e.sh` runs the whole path, post to line,
against a stub gateway; its cases 8, 9, 11 and 13 to 16 with the real Claude Code and
Codex. Cases 10 and 11 are the answers that were cut off, 12 and 13 the turns that core
ends, 14 and 15 the refusals in the middle of a turn, 16 the cut answers on Codex. Run
8, 9, 11, 13, 14 and 15 again when the Claude Code pin changes, and 9, 12, 14, 15 and
16 when the Codex pin does.
With a new Claude Code, also measure the pause between a cut-off answer and its next
call again: core's 10 seconds rest on it. Case 11 prints the longest one.
`scripts/agent-guard-outage-e2e.sh` does it for an
outage, with the real Codex, Claude Code and burrow-cli. Run it again when one of
their versions in `services/agent-host/versions.env` changes: the limit's size and
what people read rest on how those retry and what they post.

### An answer that was only begun (task 01a29e21)

An agent posts "I'll read it", uses a tool, and then the turn ends with a refused
or failed call. The person waits for the rest, so they read:

> <Agent> couldn't finish replying to this message.
> Something went wrong before <Agent> could finish.

When the reason is known (no credits, a limit, the model service is down), the
second line is the usual one. A cut-off answer has its own single line instead. When it comes is as above: a turn that recovers says
nothing.

Core reads the refused request itself
(`Platform.Chat.ReplyFailure.UnfinishedTurn`), which holds the whole turn:

* A tool used after the last post, or beside it, means the turn was unfinished: a
  post cannot contain what the agent learned later. Every tool counts but a short
  list of tidying up (typing, a reaction, memory writes, acks) in that module.
* When the post was the last thing the agent did, nobody is told: every whole
  answer is followed by such a request. "I'll look into it" whose very next request
  is refused looks the same and stays silent. Each case writes one log line, "turn
  ended with a refusal after the last message", with the cause.
* When several people wait in one turn and one of them has a post, only those
  without one are told. In one space core can tell them apart only when the post
  names its message (`in_reply_to_message_id`); if none does, all of them read the
  line.
* A pause, or usage switched off, refuses a request before it is read. Then core
  goes by the request before it: if the agent had posted and used its first tool
  only since then, nobody is told.

## Codex and Burrow's results in a script

Codex lets its model call Burrow's tools from JavaScript. The script gets JSON text in
`r.content[0].text`, a refusal sets `r.isError` and doesn't throw, and there is no
`r.structuredContent`. So core tells Codex in one sentence how to read a result
(`Platform.Federation.ScriptResults`), when it connects.

`scripts/codex-script-results.sh` asks the real model whether it keeps to that: does it
say "nothing there" although there is something, or take a refused call for an empty
result? It needs an OpenAI key and costs about $2.70 (limit: $5; an hour). Try it with
`--dry-run` first, which costs nothing. **A new `CODEX_VERSION`** in
`services/agent-host/versions.env` needs `scripts/codex-script-results.sh --small`: 3
tries, about $0.05 (limit: $0.50).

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
