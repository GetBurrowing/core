# A Codex agent that still has its Burrow credits login

For whoever runs the install. Task `01a2a006`.

When a Codex agent leaves Burrow credits, the agent host logs it out of core's
relay, removes the two settings it wrote into Codex's `config.toml`, and lets
Codex ask for its own sign-in. This page is for the two cases where that does not
happen by itself. Core refuses the old key, so nothing is spent meanwhile.

| What you see | Case |
| --- | --- |
| The agent reads crashed, and its state detail or journal says `credits_login_left: <reason>` | 1: the host would not change something |
| It says connected, answers nobody, and the agent host is older than this task | 2: the host cannot do it yet |

**After leaving credits, Codex starts every conversation without its earlier
context.** The messages are still in Burrow.

## Names used below

As root on the machine or in the container where the agent host runs, with
`codex` on the PATH:

- the agent's user: `agent-` and the last 12 characters of the agent's id
- its Codex folder: `/home/<user>/work/.codex`
- its journal: `journalctl -u burrow-agent@<agent id>`

Never print or copy `auth.json`: it is the login. `codex login status` prints part
of a key.

## Case 1: `credits_login_left`

Nothing was changed before the host refused, except for `config_not_written`.
Press **Stop** on the agent's page, do what the reason says as the agent's user,
then press **Start**. The host does the rest.

| Reason | What to do |
| --- | --- |
| `config_is_a_link` | Put a plain file in place of the link: `cp config.toml config.toml.new`, then `mv config.toml.new config.toml`. |
| `config_unreadable` | Make `config.toml` a plain file the agent's user can read, or move it away. |
| `config_multiline_text` | Burrow's lines stand below a text in triple quotes. Above the first `[section]`, delete the `openai_base_url` line that ends in `/api/agents/llm/openai/v1`, and the `model` line that came with it. |
| `config_not_written` | Usually a full disk or a folder the agent's user may not write. Fix that. |
| `logout_failed` | Look in the journal, then run `codex logout` as the agent's user with `CODEX_HOME` set to its Codex folder. |

Go on only when the login really is Burrow's. If the owner signed in to ChatGPT or
saved an own key, don't log it out.

## Case 2: an older agent host

Better: update the agent host. The agent then gets out at its next start.

If that has to wait, use the script below. It checks first and changes nothing
unless every point holds: the agent is not on credits, no ChatGPT login is saved,
the saved key starts with `brk_`, and Codex points at Burrow's relay.

1. Press **Stop** on the agent's page.
2. Save the script as `wayout.sh` where the agent host runs.
3. Always first: `bash wayout.sh check <agent id>`. Go on only if it says `STUCK`.
4. `bash wayout.sh fix <agent id>`. It must end with `DONE`. On `FAILED`, nobody
   signs in yet: that login could go to Burrow's address. With a full disk nothing
   was changed; make room and run `fix` again.
5. Restart the agent. It now asks for its ChatGPT sign-in.

After `FAILED ... still says it is logged in`, or when the connection to the
machine dropped in the middle, run `bash wayout.sh undo <agent id>` and then `fix`
again. Never leave it after `undo` alone: it puts the old `config.toml` back, and
with that Codex would send a new ChatGPT login to Burrow's address.

The script does not set the old conversations aside. If the agent fails in a
conversation from its time on credits, stop it, move
`/home/<user>/work/.burrow-codex/threads.json` away, and start it.

```bash
#!/usr/bin/env bash
# usage: wayout.sh check|fix|undo <agent id>   (as root on the agent host; prints no login and no key)
set -u; ID=$2; U=agent-${ID: -12}; H=/home/$U; C=$H/work/.codex; T=$C/config.toml; B=$C/config.toml.before-way-out; N=$C/config.toml.way-out-new; E=/etc/burrow-agents/$ID.env
as() { runuser -u "$U" -- env HOME="$H" CODEX_HOME="$C" PATH="$PATH" "$@"; }
relay() { as sed '/^[[:space:]]*\[/,$d' "$1" | grep -q '/api/agents/llm/openai/v1'; }
clean() { as awk '/^[[:space:]]*\[/{t=1} !t&&/^openai_base_url = /{r=1;next} !t&&r&&/^model = /{r=0;next} {r=0;print}' "$T"; }
check() {
  as test -f "$C/auth.json" && as test -f "$T" || { echo "STOP: no Codex login or no config, so this is not the stuck state"; return 1; }
  test -f "$E" || { echo "STOP: no environment file for this agent"; return 1; }
  grep -q '^CODEX_RELAY_KEY=' "$E" && { echo "STOP: the agent is on credits now"; return 1; }
  as grep -Eq '"(access_token|refresh_token|id_token)"[[:space:]]*:[[:space:]]*"' "$C/auth.json" && { echo "STOP: a ChatGPT login is saved"; return 1; }
  as grep -Eq '"OPENAI_API_KEY"[[:space:]]*:[[:space:]]*"brk_' "$C/auth.json" || { echo "STOP: the saved key is not a Burrow relay key (it may be the person's own)"; return 1; }
  as sed '/^[[:space:]]*\[/,$d' "$T" | grep -Eq '^openai_base_url = ".*/api/agents/llm/openai/v1"$' || { echo "STOP: Codex does not point at Burrow's relay"; return 1; }
  echo "STUCK: an old relay login, the relay address in the config, and no credits"
}
case $1 in
check) check ;;
fix) check || exit 1
  # Both copies must be complete before anything changes. A full disk stops it here.
  if ! { as cp -p "$T" "$B" && as cmp -s "$T" "$B"; }; then as rm -f "$B"
    echo "FAILED: the backup copy could not be written (is the disk full?). Nothing was changed. Don't sign in yet"; exit 1; fi
  if ! { as cp -p "$T" "$N" && clean >/dev/null && clean | as tee "$N" >/dev/null && clean | as cmp -s - "$N"; }; then as rm -f "$N" "$B"
    echo "FAILED: the new config could not be written (is the disk full?). Nothing was changed. Don't sign in yet"; exit 1; fi
  # (`clean >/dev/null` first: a failing awk prints nothing, twice, and two times nothing is equal.)
  # The address goes before the login, so no new sign-in can ever be sent to it.
  as mv -f "$N" "$T"
  if relay "$T"; then echo "FAILED: Codex still points at Burrow. Don't sign in yet"; exit 1; fi
  as codex logout >/dev/null 2>&1
  as codex login status >/dev/null 2>&1 && { echo "FAILED: Codex still says it is logged in. Don't sign in yet: run undo, then fix again"; exit 1; }
  echo "DONE: Codex no longer points at Burrow and is logged out; now restart the agent" ;;
undo) as cp -p "$B" "$T" && as cmp -s "$B" "$T" && echo "config restored" || { echo "FAILED: the old config was not restored"; exit 1; } ;;
esac
```
