# Two-install federation rig

Proves install-to-install federation (ADR 0054) end to end: two real Suite
installs on the test-rig host pair, share one channel, exchange messages both ways, catch up
after one goes offline, and stop talking after a unilateral revoke. Task
`01a199b2`.

Every step drives the real protocol entry points (`Platform.Federation.Peers.*`,
`Platform.Chat.*`) on the running server node through the rig's `rpc`
subcommand. v1 has no admin UI or HTTP API for peers (ADR 0054 section 7), so
there is nothing else to drive. No script writes peer, shared-space or cursor
rows with `Repo` directly.

Task `01a2b37e` added the scripts and the runs for mentions between installs
([below](#mentions-between-installs)). Task `01a2caea` added a real channel client
and the runs for permission requests ([below](#permission-requests)).

## What it is

`scripts/federation-two-install-rig.sh` starts two `MIX_ENV=dev` installs,
`dev-fed-a-01a199b2` and `dev-fed-b-01a199b2`, on the podman network `dev`.
Each has its own database on `dev-postgres` (`fed_a_01a199b2`,
`fed_b_01a199b2`), its own source copy, its own uploads volume and two podman
secrets (`VAULT_MASTER_KEY`, Erlang cookie). `RIG_TAG` replaces the ending
`01a199b2` in all of these names, so two tasks can each have a rig.

`scripts/federation_rig/*.exs` are evaluated on the install's node
(`rpc <a|b> <file.exs> [args]`). Each prints one `RIG <json>` line of ids,
statuses and timestamps. The rig passes through only those lines; the dev
install's debug log goes to `$RIG_OUT/rpc-<x>.log`.
`apps/platform/test/platform/federation/peers/two_install_rig_contract_test.exs`
fails CI when a `Platform.*` function one of them calls is renamed or changes
arity.

| Script | Where | Entry point |
| --- | --- | --- |
| `identity.exs` | either | `InstallIdentity.ensure!/0`: install_id, kid, fingerprint |
| `pair_propose.exs <B url>` | A | `Peers.propose/2` |
| `pair_accept.exs <A install_id> <A fingerprint>` | B | asserts the fingerprint, then `Peers.accept/2` |
| `share.exs` | A | `Chat.create_space/1`, `Chat.add_participant/2`, `Peers.share_space/2` |
| `post.exs <text> [name]` | either | `Chat.post_message/2`, as the rig's user or as the channel participant called `name` |
| `list.exs` | either | peers, fingerprints, shared rows and cursors, messages, links, `PeerConnection.status/1` |
| `revoke.exs [notify]` | A | `Peers.revoke/2`; the peer is told only with `notify` |
| `members.exs` | either, after `share.exs` | seats people and agents with `Chat.add_participant/2` and `Chat.add_space_agent/3`, sets the listening agent, installs the stub agent |
| `mentions_set.exs <off\|people\|people_and_agents>` | either | `SharedSpaces.set_inbound_mentions/3`, as the channel admin |
| `mention_list.exs` | either | what the peer last allowed (`Peers.shared_channel/2`) and what the composer offers (`MentionsHooks.build_suggestions/3`) |
| `runtime.exs` | the agent's side, after `members.exs` | an agent with a runtime of its own (`Federation.register_runtime/2`, `link_agent/2`, `activate_runtime/1`), in the shared channel and in two unshared ones, `x` and `y` |
| `say.exs <space id> <text> [name]` | either | `Chat.post_message/2` in any channel, and what the runtime's attention frame said about sharing |
| `share_channel.exs <space id>` | either | `Peers.share_space/2` for a channel that exists |
| `find.exs <text>` | either | the messages holding the text, in every channel of the install |
| `client.ts` | the client's container | plays Claude Code for a real channel client, over stdio |
| `permission_requests.sh <part>` | the test-rig host | the scripted runs for permission requests |
| `craft.exs <case>` | the sender | hand-made envelopes: `Envelope.build/4`, `Client.send_envelope/3` |
| `outcome.exs [text]` | either | per message: inbox rows, routing decisions; then the participants, the listening agent and the setting |

## Why plain http, and why dev and not release images

There is no TLS in the rig and no new dev allowance. `PEER_FEDERATION_ALLOW_HTTP`
already exists. `Platform.Federation.Peers.Config.allow_http?/0` honours it only
when `:platform, :env` is not `:prod`, and `config_test.exs` pins that it is
refused in prod. When it is on, `Client.check_url/1` skips the SSRF
private-address check and the IP pinning. The rig needs that because both peers
sit on private podman addresses, which the prod guard refuses. A release runs
`:prod`, so the rig cannot use release images.

`VAULT_MASTER_KEY` is pinned per install from a podman secret. Outside prod,
`runtime.exs` generates a random vault key on every boot, and the install's
Ed25519 signing key lives in `Platform.Vault`. Without the pin, an install that
restarts can no longer decrypt its own key.

The Erlang distribution (`--sname fed_<x>`, the cookie) is operator control
inside one container only. The two installs never talk to each other over it;
they talk only over signed HTTP envelopes.

## Prerequisites

- Run it on the test-rig host, never on a production host. `RIG_HOST` (required,
  no default) names the test-rig host's short hostname; the script refuses to
  run when `hostname -s` differs.
- `RIG_PG_PASSWORD_FILE` is the env file holding `DEV_PG_PASS` for the test
  rig's dev-postgres. There is no default.
- A core checkout of the branch to test, for example a clone from
  the test rig's core mirror.
- A cold `up` takes about 4-6 minutes, because both installs fetch and compile
  everything. A later `start` takes about 20 s. `RIG_OUT` defaults to
  `~/testruns/rig-01a199b2`.

## The sequence

Run from the checkout, with `R=scripts/federation-two-install-rig.sh`. Use
`RIG_KEEP=1` on `up`; without it, `up` tears the rig down when it exits.

```bash
export RIG_HOST=<test-rig short hostname>
export RIG_PG_PASSWORD_FILE=<env file holding DEV_PG_PASS>
RIG_KEEP=1 $R up . .                       # both 200, fingerprints printed
$R rpc a identity.exs                      # note A's install_id and fingerprint
$R rpc b identity.exs
$R rpc a pair_propose.exs http://dev-fed-b-01a199b2:4000
$R rpc b list.exs                          # pending_inbound, A's fingerprint
$R rpc b pair_accept.exs <A install_id> <A fingerprint>
$R rpc a share.exs                         # prints both space ids
$R rpc a post.exs "a->b 1"
$R rpc b post.exs "b->a 1"
sleep 15; $R rpc a list.exs; $R rpc b list.exs
$R stop b
$R rpc a post.exs "offline 1"   # then 2 and 3, 2 s apart
$R rpc a list.exs                          # cursor still at "a->b 1"; failures
podman restart dev-fed-a-01a199b2          # A's in-memory queue is lost
$R start b
$R rpc b list.exs                          # poll: "offline 1..3" arrive in order
$R rpc a post.exs "pre-revoke a"; $R rpc b post.exs "pre-revoke b"   # positive control
$R rpc a revoke.exs
$R rpc a post.exs "post-revoke a"; $R rpc b post.exs "post-revoke b"
sleep 120; $R rpc a list.exs; $R rpc b list.exs
podman logs dev-fed-a-01a199b2 2>&1 | grep 'inbox refused reason=peer_revoked'
$R down                                    # prints the empty listings
```

A message ingested from the peer is stored once with its own local id. Its
author is a system participant named `<remote author> (via <peer>)` and its
`metadata.source` is `federation_inbound`. It has a `federation_message_links`
row mapping the remote id. Its content is the peer's text inside Ingest's
external-content wrapper.

## Mentions between installs

Run after `share.exs`, on a rig where nothing else was posted. `M` stands for
the two names, as the other install's members appear in this side's copy:

```bash
M='@''[Rig Person (via Install B)] @''[Rig Helper (via Install B)]'
$R rpc a members.exs; $R rpc b members.exs    # note B's admin ids for `fields`
for s in off people people_and_agents; do     # runs 1 to 3
  $R rpc b mentions_set.exs $s; sleep 3; $R rpc a mention_list.exs
  $R rpc a post.exs "run-$s $M" "Rig Person"
done
$R rpc a post.exs "run-plain nobody is named here" "Rig Person"
$R rpc a mentions_set.exs off                 # run 4: one direction only
$R rpc b post.exs "run-back $M" "Rig Person"
$R rpc a mentions_set.exs people_and_agents   # run 6b: agents naming agents
$R rpc a post.exs "run-agent-a $M" "Rig Helper"
$R rpc b post.exs "run-agent-b $M" "Rig Helper"
sleep 12; $R rpc b outcome.exs; $R rpc a outcome.exs
$R stop b; $R start b; $R rpc b members.exs   # empties the limits' windows
for c in outside twins twice agent_kind; do $R rpc a craft.exs $c; done     # run 5
$R rpc a craft.exs fields <B admin user_id> <B admin participant_id>
$R rpc a craft.exs no_kind                    # run 6a: seven, six may wake
sleep 12; $R rpc b outcome.exs craft; $R rpc b outcome.exs "stub answer"
$R rpc b mentions_set.exs off; sleep 3; $R rpc a mention_list.exs
$R rpc b mentions_set.exs people_and_agents; sleep 3; $R rpc a mention_list.exs
$R rpc a revoke.exs notify; $R rpc a mention_list.exs; $R rpc b mention_list.exs
```

Run 7 needs a second `up` with an older checkout for A, `up <old> <new>`. The
scripts come from the checkout that runs the rig, on both sides. Do not run
`mentions_set.exs` or `mention_list.exs` on the older install: it has neither.

**The agent.** `members.exs` installs a runtime stub on the node: a module set
as `:chat_agent_module` that answers every prompt with a fixed sentence saying
whether the prompt held the external-content wrapper and the "Recently,
elsewhere" block. There is no model and no credential. The answer is stored
through AgentResponder's normal reply path and relayed like any other. The stub
is in memory, so run `members.exs` again after a restart.

**The limits** live in memory in fixed 10-minute windows. The restart before the
hand-made envelopes empties them, because runs 1 to 3 already used some. No
limit is changed for a run.

**Reading a zero.** `outcome.exs` prints one line for every message, so "nobody"
is an empty list on a line that is there. Its positive control is the same
script's non-empty line in the same run.

## Permission requests

Where a real channel client's permission requests end up (ADR 0054, "Permission
requests and shared channels"). The client is a checkout of
`burrow-channel-claude-code`, run by `client start` in a container of its own.
`client.ts` starts its real entry point, completes the MCP handshake, sends
`notifications/claude/channel/permission_request` on demand and keeps what the
client sends back. There is no Claude Code, no model and no person's credential.
The relay is set only for that container, and only when `RIG_RELAY` is.

```bash
P=scripts/federation_rig/permission_requests.sh
RIG_KEEP=1 $R up . .
$P pair                                # pairs, shares, makes the agent on B
$P new <new client checkout>           # runs (a) to (e), then without the relay
$P old-client <old client checkout>    # run (f), after `new` on the same rig
$R down
RIG_KEEP=1 $R up . <older core checkout>
$P pair
$P old-core <new client checkout>      # run (f)
$R down
```

Each line is `PASS`, `FAIL` or `KNOWN`, followed by the JSON it was read from. A
request is looked for in every channel of both installs. "Nowhere" also says how
many messages were read, and the same run has a request that does arrive.
`KNOWN` is what an older side does not protect: measured, not passed.

By hand: `$R client call request <five letters>`, `$R client call reply <space id>
<text>`, `$R client call seen [text]`, `$R client call status`.

## Troubleshooting

- **`up` waits and one install's log stands still during the first compile.** A
  package was downloading a precompiled library and the connection hung; there
  is no timeout on that download. Seen on B in tasks `01a2b37e` and `01a2caea`. Restart
  that container by its exact name (`podman restart dev-fed-<x>-01a199b2`): the
  boot command starts over on the warm copy. `up` may look at the wrong moment
  and end with "exited before ... answered". With `RIG_KEEP=1` nothing is lost:
  `start <x>` waits for the install.

## Where the catch-up cursor lives (correction to the ticket's wording)

The cursor is on the **sending** side. It is
`federation_shared_spaces.outbound_cursor_message_id` on the sender's row: A's
owner row for messages A posts, B's replica row for messages B posts. It
advances only when the peer answers 2xx with `"ok": true`. A `PeerConnection`
replays from it on every start, so when B is offline, **A replays to B from A's
cursor**. B does not "catch up from its cursor".

The rig proves the replay is durable. A is restarted while B is down, so A's
in-memory queue is gone and only the cursor carries the gap.

`PeerConnection` backs off up to 60 s and opens its breaker after 5 consecutive
failures. Allow about 90 s after B returns before you call a message missing.
In the measured run the three messages landed about 50 s after B answered
again: B back 01:57:03Z, arrivals 01:57:53-54Z. In an earlier unrecorded run
it was about 2 s. The gap is the connection's backoff, not B.

## Revoke is unilateral

`revoke.exs` uses `notify: false`, so B is never told. A marks the peer and its
shared rows `revoked` and stops its `PeerConnection`. A sends nothing more, and
A's inbox refuses every envelope from B with `403`
(`inbox refused reason=peer_revoked`). B still considers the peer active. Its
connection keeps retrying, its breaker opens, and B's cursor stays at the last
message A accepted.

## Teardown

`down` removes both containers, drops both databases, removes the four secrets,
the two uploads volumes and the source copies. It then prints the listings and
fails if any is not empty. The listings match the rig's own names exactly. A
bare `01a199b2` filter also matches this task's `core-test-*` containers and
`platform_test_*` databases. Measured: a concurrent test run made a bare-filter
teardown report a leftover. If you check by hand with `--filter name=01a199b2`,
expect those while a test run is going. `$RIG_OUT` keeps only `rig.log` and
`rpc-<x>.log`.

## Measured run

On the test-rig host, 2026-11-02, from a fresh clone of `task/01a199b2-b20c-7000-a5b5-f55e7ecfdf5d`
at `9677ec071` (the scripts as committed). Driver output is in the execution
space of task 01a199b2. All times are UTC. A message id is the id on the
install named in its column.

**Up.** Started at 01:48:49. Both installs answered 200 at 01:55:26, and each
reached the other over `dev` at 01:55:27.

| Install | install_id | fingerprint |
| --- | --- | --- |
| A | `01a199f7-f327-7000-8376-2bab61f31907` | `3c22c1b5875dc19cd04e47100c5d283aedf8e238af045b3ce5d7ec65063f0fa9` |
| B | `01a199f7-f551-7000-a75b-e574180ad973` | `6c04977c73dbb302dd75125b59f0321e94497a6f91b11c1a53a77f7169e8c8d8` |

**Pair.**
- Propose: A's peer row `01a199f8-03db-7000-9002-2d9215944f6c` was
  `pending_outbound` at 01:55:30.396.
- B's row `01a199f8-05b6-7000-b39b-98fb4435035c` was `pending_inbound`, holding
  A's fingerprint `3c22c1b5…`.
- `pair_accept.exs` matched that fingerprint, and both rows were `active` at
  01:55:32.120.

**Share.**
- A's space `01a199f8-1424-7000-8cb2-8f7c6f57e25a` is the owner row.
- B's replica is `01a199f8-150e-7000-a519-7d60609d5b12`.

**Both ways.** Each message is stored once on each side, with one link row.

| Message | origin id, inserted_at | far-side id, inserted_at, source |
| --- | --- | --- |
| `a->b 1` (A) | `01a199f8-16f9-7000-89b2-6ec779067ceb` 01:55:35.289 | B `01a199f8-183f-7000-a8a8-fffbcedcc272` 01:55:35.616, `federation_inbound` |
| `b->a 1` (B) | `01a199f8-18c2-7000-8e77-f5d4d66b1376` 01:55:35.746 | A `01a199f8-19d1-7000-892d-a5a1fb7c281c` 01:55:36.017, `federation_inbound` |

The far-side author was the system participant `Rig user 01a199f7 (via
dev-fed-<x>-01a199b2)`. Both installs' ids start `01a199f7` because UUIDv7 is
time-ordered, so the 8-character label is the same on both sides.

**Offline catch-up.**
- B stopped at 01:55:53.
- A posted three messages while B was down.
- At 01:56:06 A's cursor was still `01a199f8-16f9…` (`a->b 1`). Its connection
  showed 3 consecutive failures (`{:transport, :nxdomain}`) and a queue of 2.
- A restarted at 01:56:06 and was back at 01:56:21. Its cursor was unchanged,
  and its new connection had re-queued from the cursor.
- B answered 200 again at 01:57:03.
- The three messages arrived on B in id order, one link row each.
- A's cursor advanced to `01a199f8-7307…` (`offline 3`). A could still sign
  after its restart.

| Message | A id, inserted_at | B id, inserted_at (arrival) |
| --- | --- | --- |
| `offline 1` | `01a199f8-5fa2-7000-a5ea-fd91ba66307f` 01:55:53.891 | `01a199fa-340e-7000-bf3a-2ab54f4d26d3` 01:57:53.807 |
| `offline 2` | `01a199f8-6984-7000-9309-c404e8236b08` 01:55:56.421 | `01a199fa-35bc-7000-a733-505fb6020b7c` 01:57:54.237 |
| `offline 3` | `01a199f8-7307-7000-aca6-5d89f637412d` 01:55:58.856 | `01a199fa-377c-7000-97b8-359844e66efe` 01:57:54.685 |

**Revoke.**
- Positive control: `pre-revoke a` (A `01a199fa-442c…`) reached B as
  `01a199fa-45eb…` at 01:57:58.380. `pre-revoke b` (B `01a199fa-47d0…`) reached
  A as `01a199fa-49fd…` at 01:57:59.421.
- `revoke.exs` ran at 01:58:16.151. A's peer row and shared row became
  `revoked` with `revoked_by: local`, and A had no PeerConnection.
- `post-revoke a` (A `01a199fa-8eb1-7000-8d8a-54b252e8c156`, 01:58:17.009)
  never reached B, and no new link row appeared.
- `post-revoke b` (B `01a199fa-91cb-7000-8a87-9889e9452cdd`, 01:58:17.803)
  never reached A.
- After 120 s, B's connection to A showed breaker `open`, 8 consecutive
  failures, last error `{:http_status, 403}`. A's log held 8
  `inbox refused reason=peer_revoked` lines. B's cursor stayed at
  `01a199fa-47d0…` (`pre-revoke b`).

**Down.**
- Ran at 02:00:19-02:00:37. Every rig listing was empty.
- Independent checks were also empty: `podman ps -a --filter name=01a199b2`,
  `podman volume ls | grep 01a199b2`, `podman secret ls | grep 01a199b2` and
  `psql -lqt | grep 01a199b2`.
- `$RIG_OUT` held only the logs, and there was no rig process left.
- dev-postgres kept the same start time.
- The `dev-platform-*` count was 72 just before and 72 just after the `down`.
  It had been 73 when the run started: another agent's container went away
  while the run was going. Nothing in the rig touches those names.

## Measured run: mentions between installs

On the test-rig host, 2026-12-31, task `01a2b37e`, scripts and code of
`a102e8c8d`. Times are UTC; a message id is the id on the install named. A is
the owner of the channel, B holds the replica. Every message below arrived, with
its text, once.

**Runs 1 to 3: B's setting.** One message from A's `Rig Person` naming B's
`Rig Person` and `Rig Helper`. `Rig Listener` was B's listening agent throughout.

| B's setting | id on B | inbox rows | decisions | agent answers |
| --- | --- | --- | --- | --- |
| off | `01a2cb3b-29ab-7000-9b94-d9e75dcb919d` | 0 | none | 0 |
| people | `01a2cb3b-3904-7000-a51a-174603b46e8d` | 1, Rig Person | mention Rig Person | 0 |
| people_and_agents | `01a2cb3b-4821-7000-b43a-513874f543f9` | 1, Rig Person | mention Rig Person, mention Rig Helper | 1 |

- The answer (B `01a2cb3b-4849-7000-8894-5470d31823ad`) reached A as
  `01a2cb3b-48a3-7000-9b6e-5427eb00abc2`. Its prompt held the wrapper and no
  "Recently, elsewhere" block. The rig's agents have no other conversations, so
  the second half has no positive control here; the unit test has one.
- A message naming nobody (B `01a2cb3b-4941-7000-ae61-e28dc032fc13`) and one
  naming a person and an agent outside the channel (B
  `01a2cb3b-4a66-7000-a9a8-cdba2ddbd1ed`): no row, no decision, nobody added.
- The inbox title was `@Mention from Rig Person (via dev-fed-a-01a199b2) in
  #fed-rig ... (shared by dev-fed-a-01a199b2)`.

**Run 4: one direction only.** B on people_and_agents, A off. B's message
reached A as `01a2cb3b-599c-7000-bf71-323efe47542d`: no row, no decision. B's
setting did not change A's: the audit rows of each side list only its own
changes.

**Run 5: hand-made envelopes,** B on people_and_agents. Every one was answered 200.

| Case | id on B | Result |
| --- | --- | --- |
| a person and an agent outside the channel | `01a2cb3b-bfab-7000-a181-346205582043` | no row, no decision, nobody added |
| a name two members share, beside Rig Person | `01a2cb3b-c137-7000-a43f-fe76bd3bb79e` | Rig Person only |
| the same id twice | `01a2cb3b-c285-7000-be88-6495418b4950` | second answered `already_applied`; one message, one row |
| author kind `agent` | `01a2cb3b-c40b-7000-8429-259a45763208` | the person is notified, the agent not woken |
| forged `peer_mentions`, `inbound_mentions`, a local admin's id as author | `01a2cb3b-c56b-7000-bedc-b96b7e6d7a71` | no row, no decision, setting unchanged |

**Run 6: limits and loops.**

- Seven messages without an author kind, each naming Rig Helper, B
  `01a2cb3b-c6cb-7000-ace3-27d4cdbfa922` to `01a2cb3b-c8ad-7000-a1f4-655cfaba1ed9`:
  six mention decisions and six answers. The seventh arrived and woke nobody.
- Both sides on people_and_agents, each side's `Rig Helper` naming the other's
  helper and person (B `01a2cb3b-5bc8-7000-94ef-c49d3429bffe`, A
  `01a2cb3b-5cdd-7000-9036-bbe2fa2de8d3`): each person got one row, no agent was
  woken.

**The member list** B sent, as A stored it. Each arrived within 0.1 s of the
change, and each entry holds only `name`, `kind` and `ref`.

| B's setting | `peer_mentions` | members | A's composer |
| --- | --- | --- | --- |
| off | off | none | "dev-fed-b-01a199b2 hasn't turned on mentions for this channel." |
| people | people | Rig Admin, Rig Person | both, `(via dev-fed-b-01a199b2)` |
| people_and_agents | people_and_agents | the same and the agents Rig Helper, Rig Listener | all four |
| off again | off | none | the same sentence |
| after `revoke.exs notify` | null | none, on both installs | nothing |

The two people called `Rig Twin` were never on a list.

**A defect found here.** In the first run of the day, at `93082d813`, the answer
of `Rig Helper` was routed to `Rig Listener`, B's listening agent, which answered
too: one outside mention, two agents. A local mention makes the named agent the
listening one, so its answer has nobody to reach; a peer's mention does not.
`InboundMentions.answering?/2` now keeps such an answer from the listening agent.
The unit test "the named agent's answer does not wake the listening agent" failed
before the fix, and the runs above were made after it.

**Run 7: an older install.** A second `up` with A at `0a1bf54fc`, the commit
before this task, and B at `a102e8c8d` on people_and_agents.

- A's person naming B's person and agent (B
  `01a2cb3e-af4e-7000-90dc-45ee4724eca9`): one row, two mention decisions, one
  answer, which reached A as `01a2cb3e-affa-7000-8e60-ae6317c57424`.
- B's message naming A's members reached A as plain text
  (`01a2cb3e-c085-7000-b23d-20e58735d38b`): no row, no decision.
- A answered B's member list with a 400. B logged `mention list not taken
  reason=:unsupported_type` once. Its message connection stayed `closed` with 0
  failures, and a message posted 60 s later arrived
  (`01a2cb3f-ac2a-7000-87cc-ffe6a9412c56`).
- B has no list from A, so its composer adds nobody and says nothing.

**Down.** Every listing was empty after each of the two rigs.

**Earlier runs,** with throwaway scripts, task `01a2b37e`:

- At `8d2e1f857`: people only 1 row and 0 agent decisions (B
  `01a2caf9-e95b-7000-bc09-defbfc90fccb`), off 0 and 0 (B
  `01a2cafa-0884-7000-bfee-d364c8224707`), people and agents 1 and 1 (B
  `01a2cafa-27b8-7000-94c8-f145fd67a343`).
- At `2726b96a0`, with a real channel client on B instead of a stub: two mentions
  woke it twice, one of them held while it was offline, and both answers reached
  A. Two messages naming nobody woke nothing. No model was involved, and the
  other runtimes were not run.

## Measured run: permission requests

On the test-rig host, 2026-12-31, task `01a2caea`. Core and scripts of core PR
#587, before #530 and later changes on main were merged into it. The new client
was 0.5.2, with the same files as `9898721c9` on its main; the old one was
`6ea49cdaa` (0.5.1), the older core `559999262`. The agent is on B, and B's setting for A
is People and agents. Ids are B's unless A is named. No request was on A in any
run but the two marked "not protected".

**New client, new core, the relay on.**

| Run | What happened before | The request | Positive control in the same run |
| --- | --- | --- | --- |
| (b) | a fresh client, then A's mention `01a2cca5-0bbd-7000-8e27-eeba91002850` | nowhere | the mention reached the session |
| (b) | then a local mention in the shared channel, `01a2cca5-22c3-7000-9705-1721de282854` | nowhere | after a local mention in x, the next one is in x, `01a2cca5-437d-7000-a408-5eae1c70d42b` |
| (a) | A's mention `01a2cca5-4ec9-7000-a25d-142670596ea8`, answered in the shared channel | x, `01a2cca5-5b99-7000-8d4a-b5bcd9617bb9` | the answer is on A, `01a2cca5-5a25-7000-a6c4-6b574c9b6e5f` |
| (c) | a local mention in the shared channel, `01a2cca5-6a20-7000-8c53-69cbfeb5e901` | x, `01a2cca5-77ac-7000-9a78-580fc6d7a70c` | the mention reached the session |
| (d) | the request was in x, `01a2cca5-fdad-7000-b1d4-8d485f5f527a`; then x is shared, and no message follows | y, `01a2cca6-09a4-7000-9dcf-78a8f01d8617` | an ordinary message in x reached A, `01a2cca6-14d9-7000-a712-46677a02f563` |

- In (d) the client had seen no frame that says x is shared, so it was core's
  refusal that sent the request to y.
- After a restart of B, a new message in x reached A
  (`01a2cca6-5c68-7000-a066-39008e40db87`), and still no request was there.
- **(e) Answers to the request of (c).** A posted `yes` and `no` with its id, each
  alone and each naming the agent. The two that named it arrived as wrapped
  messages (`01a2cca5-98b6-7000-943a-56f6ab9a5be2`,
  `01a2cca5-a3b4-7000-bd4f-6243e3fc8849`); the client passed on no answer. Then a
  person in x posted `yes` with the id: one answer, allow. The agent had just
  answered in y (`01a2cca5-c66d-7000-b7ec-e540ed46be4a`), and an ordinary message
  in x (`01a2cca5-c88b-7000-847c-c44f7d795b05`) did carry the "Recently, elsewhere"
  block.

**(f) One side older.** Messages arrived and were answered both ways, over one
connection without an error.

| | Relay on: after a local mention | after A's mention |
| --- | --- | --- |
| old client, new core | y, `01a2cca6-fa6f-7000-9d23-cc3465935863` | **not protected:** in the shared channel, `01a2cca7-1d31-7000-9981-be7a4ebf24d4`, and on A, `01a2cca7-1df1-7000-a00c-2e1c65da8117` |
| new client, old core | x, `01a2ccaa-1bfb-7000-b1b8-ddf4ba033cde` | x, `01a2ccaa-342a-7000-8ba1-def4821cbea4` |

- **New client, old core, also not protected:** a fresh client that had no message
  from A yet, after a local mention in the shared channel. The request was in the
  shared channel (`01a2ccaa-69da-7000-8522-b340803aeb9b`) and on A
  (`01a2ccaa-6a17-7000-b0a1-b7735192d6e7`). Once a message from A had arrived, the
  same mention left the requests in x (`01a2ccaa-4b52-7000-9860-cfef1be28e7a`).
  That a channel shared later is not noticed either follows from this and was not
  run.

**The relay not configured,** in all three pairs: the client declares no relay,
messages and answers work, and a request is posted nowhere.

**Down.** Every listing was empty after each rig.
