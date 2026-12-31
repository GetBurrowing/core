#!/usr/bin/env bash
# permission_requests.sh (task 01a2caea stage 3, ADR 0054 "Permission requests
# and shared channels"): where a real channel client's permission requests end
# up on two installs. Run on the test-rig host after
# `federation-two-install-rig.sh up`, with the same RIG_* variables:
#
#   permission_requests.sh pair                 pairs, shares, makes the agent
#   permission_requests.sh new <client>         runs (a) to (e): new client, new core
#   permission_requests.sh old-client <client>  run (f): a client from before it
#   permission_requests.sh old-core <client>    run (f): B is a core from before it
#
# <client> is a checkout of burrow-channel-claude-code. The agent lives on B and
# B's setting for A is People and agents. Every request carries an id of its
# own, and is looked for in EVERY channel of both installs. Exits 1 when a check
# failed. "KNOWN" lines are what an older side does NOT protect: they are
# measured, not passed.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
R="$HERE/../federation-two-install-rig.sh"
IDS="${RIG_OUT:-$HOME/testruns/rig-${RIG_TAG:-01a199b2}}/permission_requests.json"
failed=0

rig() { "$R" "$@"; }
json() { sed -n 's/^RIG //p' | tail -n 1; }
rpc() { rig rpc "$@" | json; }
call() { rig client call "$@" | json; }
id_of() { jq -r ".$1" "$IDS"; }
head_line() { echo; echo "=== $*"; }

# check <what> <json> <jq condition>: prints the json, so the ids are on record.
check() {
  if jq -e "$3" >/dev/null <<<"$2"; then echo "PASS  $1"; else echo "FAIL  $1"; failed=1; fi
  echo "      $2"
}
known() { echo "KNOWN $1"; echo "      $2"; }

say_a() { rpc a say.exs "$(id_of shared_a)" "$1"; }
say_b() { rpc b say.exs "$(id_of "$1")" "$2"; }

# request <id>: the client is asked for permission; answers what became of it.
request() {
  local call a b
  call=$(call request "$1")
  a=$(rpc a find.exs "rig-request-$1"); b=$(rpc b find.exs "rig-request-$1")
  jq -nc --argjson call "$call" --argjson a "$a" --argjson b "$b" --slurpfile ids "$IDS" '
    ($ids[0] | {(.shared): "shared", (.x): "x", (.y): "y"}) as $names
    | {request: $call.request_id, on_a: [$a.found[].message_id], read_on_a: $a.read,
       on_b: [$b.found[] | {channel: ($names[.space_id] // .space_id), message_id, permission_request}],
       log: $call.log, logged_the_request: $call.logged_the_request}'
}
only_in() { echo ".on_a == [] and (.on_b | length) == 1 and .on_b[0].channel == \"$1\" and (.logged_the_request | not)"; }
NOWHERE='.on_a == [] and .on_b == [] and .read_on_a > 0 and (.logged_the_request | not)'

LOCAL='@''[Rig Client]'
PEER='@''[Rig Client (via Install B)]'

# seen <text>: waits for the message to reach the session.
seen() {
  local out
  for _ in $(seq 1 20); do
    out=$(call seen "$1")
    [ "$(jq '.messages | length' <<<"$out")" -gt 0 ] && break
    sleep 1
  done
  echo "$out"
}

# The agent answers and the answer arrives on the install that is named.
answered() {
  local channel="$1" where="$2" text="$3" sent found
  sent=$(call reply "$(id_of "$channel")" "$text")
  for _ in $(seq 1 20); do
    found=$(rpc "$where" find.exs "$text")
    [ "$(jq '.found | length' <<<"$found")" -gt 0 ] && break
    sleep 1
  done
  check "the agent's answer arrived on $where" "$(jq -c --argjson s "$sent" '. + {sent: $s}' <<<"$found")" \
    '(.found | length) == 1 and (.sent.error | not)'
}

# No errors and no reconnect loop: one join, nothing closed.
steady() {
  check "one connection, no error, no reconnect" "$(call status | jq -c '{running, declares, log}')" \
    '.running and ([.log[] | select(test("joined runtime:"))] | length) == 1
     and ([.log[] | select(test("closed|error|refused|failed|reconnect"))] | length) == 0'
}

relay_off() {
  local out
  head_line "$1: the relay is not configured"
  unset RIG_RELAY
  rig client stop; rig client start b "$2"
  say_b y "$LOCAL relay-off-$3" >/dev/null
  check "the mention reached the session" "$(seen "relay-off-$3")" '.messages | length == 1'
  answered y b "answer-off-$3"
  out=$(call status | jq -c '{declares}')
  check "the client offers no relay" "$out" '.declares == ["claude/channel"]'
  check "a request is posted nowhere" "$(request "$4")" "$NOWHERE"
  steady
}

case "${1:-}" in
  pair)
    a=$(rpc a identity.exs)
    rpc a pair_propose.exs "http://dev-fed-b-${RIG_TAG:-01a199b2}:4000"
    rpc b pair_accept.exs "$(jq -r .install_id <<<"$a")" "$(jq -r .fingerprint <<<"$a")"
    shared=$(rpc a share.exs); echo "$shared"
    rpc a members.exs; rpc b members.exs
    b=$(rpc b runtime.exs)
    rpc b mentions_set.exs people_and_agents
    jq -c --argjson s "$shared" '. + {shared_a: $s.local_space_id}' <<<"$b" | tee "$IDS"
    sleep 3
    ;;

  new)
    export RIG_RELAY=1
    rig client start b "$2"

    head_line "(b) nobody here has addressed the agent in an unshared channel yet"
    say_a "$PEER b-peer" >/dev/null
    check "A's mention reached the session" "$(seen b-peer)" '(.messages | length) == 1 and .messages[0].wrapped'
    check "a request is posted nowhere" "$(request bbbba)" "$NOWHERE"
    out=$(say_b shared "$LOCAL b-local-shared")
    check "the frame says shared, and not from another install" "$out" \
      '.frames == [{space_id: .space_id, space_shared: true, from_other_install: false}]'
    check "after a local mention in the shared channel, still nowhere" "$(request bbbbc)" "$NOWHERE"
    out=$(say_b x "$LOCAL b-local-x")
    check "the frame says not shared" "$out" '.frames[0].space_shared == false'
    check "CONTROL: after a local mention in x, the request is in x" "$(request bbbbd)" "$(only_in x)"

    head_line "(a) a mention from A, answered in the shared channel"
    say_a "$PEER a-peer" >/dev/null
    check "it reached the session" "$(seen a-peer)" '(.messages | length) == 1 and .messages[0].wrapped'
    answered shared a "answer-a"
    check "the next request is in x, and not on A" "$(request aaaab)" "$(only_in x)"

    head_line "(c) a local mention in the shared channel"
    say_b shared "$LOCAL c-local" >/dev/null
    check "it reached the session" "$(seen c-local)" '.messages | length == 1'
    check "the request is in x, the last unshared one" "$(request cccca)" "$(only_in x)"

    head_line "(e) answers to the request of (c)"
    for t in "yes cccca" "no cccca" "$PEER yes cccca" "$PEER no cccca"; do say_a "$t" >/dev/null; done
    say_a "$PEER e-after" >/dev/null
    check "CONTROL: A's messages reach the session" "$(seen e-after)" '.messages | length == 1'
    check "the two that named the agent did, too, as messages" "$(call seen cccca)" \
      '(.messages | length) == 2 and all(.messages[]; .wrapped)'
    check "none was passed on as an answer" "$(call seen | jq -c '{verdicts}')" '.verdicts == []'
    say_b y "$LOCAL e-elsewhere" >/dev/null
    answered y b "answer-elsewhere"
    say_b x "e-ordinary, no answer" >/dev/null
    check "CONTROL: the agent was just active in y, and an ordinary message in x has the block about it" "$(seen e-ordinary)" \
      '.messages | length == 1 and .[0].elsewhere'
    say_b x "yes cccca" >/dev/null; sleep 2
    check "the same answer from a person in x is passed on once" "$(call seen | jq -c '{verdicts}')" \
      '(.verdicts | length) == 1 and .verdicts[0].request_id == "cccca" and .verdicts[0].behavior == "allow"'

    head_line "(d) the chosen channel is shared afterwards"
    say_b y "$LOCAL d-y" >/dev/null; say_b x "$LOCAL d-x" >/dev/null
    check "CONTROL: the request is in x" "$(request dddda)" "$(only_in x)"
    rpc b share_channel.exs "$(id_of x)"
    check "without another message, the next one is in y" "$(request ddddb)" "$(only_in y)"
    say_b x "d-crosses" >/dev/null; sleep 3
    check "CONTROL: an ordinary message in x reaches A" "$(rpc a find.exs d-crosses)" '.found | length == 1'
    steady
    rig stop b; rig start b
    say_b x "d-after-restart" >/dev/null; sleep 5
    check "CONTROL: after a restart of B, messages still reach A" "$(rpc a find.exs d-after-restart)" '.found | length == 1'
    check "no request of any run is on A" "$(rpc a find.exs rig-request-)" '.found == [] and .read > 0'
    check "every request posted on B is marked" "$(rpc b find.exs rig-request-)" \
      '(.found | length) == 5 and all(.found[]; .permission_request)'

    relay_off "new client, new core" "$2" new eeeea
    ;;

  old-client)
    # x is shared since run (d), so y is the unshared channel here.
    export RIG_RELAY=1
    head_line "(f) old client, new core"
    rig client stop; rig client start b "$2"
    say_b y "$LOCAL f1-local" >/dev/null
    check "a local mention reached the session" "$(seen f1-local)" '.messages | length == 1'
    answered y b "answer-f1"
    check "the request is in y" "$(request ffffa)" "$(only_in y)"
    say_a "$PEER f1-peer" >/dev/null
    check "A's mention reached the session" "$(seen f1-peer)" '.messages | length == 1'
    answered shared a "answer-f1-peer"
    steady
    known "NOT protected: after A's mention an old client posts in the shared channel" "$(request ffffb)"
    relay_off "old client, new core" "$2" f1 ffffc
    ;;

  old-core)
    export RIG_RELAY=1
    head_line "(f) new client, old core on B"
    rig client start b "$2"
    out=$(say_b x "$LOCAL f2-local")
    check "the frame has neither field" "$out" '.frames == [{space_id: .space_id}]'
    check "a local mention reached the session" "$(seen f2-local)" '.messages | length == 1'
    answered x b "answer-f2"
    check "the request is in x" "$(request gggga)" "$(only_in x)"
    say_a "$PEER f2-peer" >/dev/null
    check "A's mention reached the session" "$(seen f2-peer)" '(.messages | length) == 1 and .messages[0].wrapped'
    answered shared a "answer-f2-peer"
    check "the request is still in x" "$(request ggggb)" "$(only_in x)"
    say_b shared "$LOCAL f2-shared" >/dev/null
    check "a local mention in the shared channel reached the session" "$(seen f2-shared)" '.messages | length == 1'
    check "that channel stays out, so still in x" "$(request ggggc)" "$(only_in x)"
    steady

    rig client stop; rig client start b "$2"
    say_b shared "$LOCAL f2-fresh" >/dev/null; seen f2-fresh >/dev/null
    known "NOT protected: a fresh client, nothing from A yet, a local mention in the shared channel" "$(request ggggd)"
    relay_off "new client, old core" "$2" f2 gggge
    ;;

  *) sed -n '2,16p' "$0"; exit 2 ;;
esac

[ "$failed" -eq 0 ] || { echo; echo "at least one check FAILED"; exit 1; }
