# agent-host

Runs a Burrow install's native agents (core task 01a10322). TypeScript on bun.

- It dials **out** to core at `${BURROW_CORE_URL}/agent-host/websocket` and
  presents `AGENT_HOST_TOKEN` in the `x-agent-host-token` header. Core pushes
  commands down that channel. Core is never given a container-runtime socket
  or the host's D-Bus (the opt-in "Full root" below puts the socket in the host,
  never in core).
- Every agent is a systemd unit, `burrow-agent@<agent id>.service`, running as
  its own OS user `agent-<last 12 hex of the id>`. The user has a 0700 home, a
  0600 env file at `/etc/burrow-agents/<id>.env` and a 0700 tmux dir at
  `/run/burrow-agents/<id>`. The unit runs the real Claude Code through
  `burrow claude`. burrow-cli does the wiring, answers the launch dialogs, and
  classifies the pane (`burrow pane-status`). This daemon has no pane
  classifier of its own.
- **Per-agent users stop agents from crossing into each other BY ACCIDENT.
  They are not a security boundary.** An install is one trust group, and an
  agent with sudo can read every other agent's home, env file and tokens.
- This daemon never types into an agent's pane. It relays what suite-cli's
  status file reports: that a login is needed, and the step's name. Never a
  login URL or code: whatever else the status file holds stays on this host
  (core task 01a17b10).
- Claude subscription login (core task 01a1b365, `src/claude_login.ts`;
  until then this daemon never handled a Claude login code). On
  `agent.claude_login_start` it runs the agent's own `claude auth login` as
  the agent, over a plain pipe (measured on 2.1.295 and 2.1.354: no tty is
  needed), and answers with the claude.ai or claude.com sign-in URL in that
  ref'd reply only. On
  `agent.claude_login_code` it writes the owner's pasted code to that child's
  stdin and nowhere else (no argv, no log, no tmux, no status file), lets
  `claude auth status --json` decide, and on `ok` restarts the agent's unit.
  Whether core sends a code at all is core's side of that task. By
  default (`api_key` login mode) a native agent logs in with an Anthropic API
  key a manager saves in Burrow,
  which reaches ONLY that agent's 0600 env file as `ANTHROPIC_API_KEY`
  (stage 6). suite-cli answers Claude Code's "use this API key?" prompt for
  that key only. The other mode, `operator`, is below.
- `agent.pane` returns the agent's recent pane text for Burrow's read-only
  "Recent output" (`src/pane.ts`): captured as the agent, withheld whole
  while a login screen is up, scrubbed of credential-shaped strings.
- The owner's remote terminal is always on for a hosted Claude agent (core
  task 01a1f4c6, `src/terminal_host.ts`). Every unit start runs `burrow claude
  --session suite-agent --remote-terminal`, which records the opt-in on the
  agent folder's record. The runner then keeps one child running beside the
  session: `burrow watch --no-install --host-only --interval 10`. That child
  serves `terminal:<runtime_id>` and nothing else: it never types into the
  pane, and with config access off it never registers `runtime_host:`. It is
  restarted 5 s after it exits, and it never stops the agent. A restart, an
  image update or a container restart needs no owner action. Who may open the
  terminal is core's decision alone (TerminalViewChannel, on the runtime's
  current owner).

## How a start waits for Burrow (core task 01a29e5b)

An engine asks Burrow for its tools once, as it starts. One that starts while
core is down gets none, works on without them, and nothing asks again. So the
runner starts no engine, on any harness, before `burrow tools-ready --wait`
says Burrow lists this agent's tools (`src/burrow_ready.ts`). There is no time
limit. What ends the wait:

- Burrow answers: the engine starts.
- Burrow refuses the agent's token (three times over 30 s): the engine does not
  start, the runner exits 1, and systemd tries again within its start limit
  (5 starts in 300 s). After that only a start with `by_person` (a person's
  Start, Restart, new key or sign-in) clears the limit and starts at once;
  Doctor's restart and a host that comes back do not.
- A stop, at once.
- A burrow-cli without the verb: the engine starts as it did before.

The runner keeps one small file about it in the agent's home,
`~/.local/state/burrow/sessions/suite-agent.burrow-tools.json`, and the daemon
lays it over what the harness reports:

| State file | Burrow shows | Meaning |
| --- | --- | --- |
| `waiting` | `starting`, `waiting_for_burrow` | The start waits, as above. |
| `refused` | `crashed`, `token_refused` | Burrow refuses the token. |
| `missing` | `running`, `burrow_tools_missing` | The engine runs without Burrow's tools. |

While core is away it cannot be told, so the daemon also logs it on the host:
`agent <id>: waiting for Burrow for 2 minutes`, then every 10 minutes, then
once when it is over. That check does not need the connection to core.

### One more look after a Claude start

Core can still go away in the seconds between the wait and Claude's question.
For Claude Code only, the runner asks `burrow tools-ready` after the launch
whether the tools were listed since, and stops asking once they were
(`src/second_look.ts`). If Burrow has answered for 30 s, the input box is up
and nothing listed the tools, the agent is `missing`, and the runner restarts
Claude ONCE, inside the same unit start, and only while it is idle:

- the screen has not changed for 40 s, captured every second;
- nothing runs under Claude but the processes noted in its first 30 s. Shells,
  and whatever runs below one, are never noted: they are always work;
- the channel server is then stopped for 10 s, and nothing shows up on the
  screen and nothing lies unread for it.

The last point is what keeps a message from getting lost. The channel server
tells core a message has arrived as soon as Claude has it, and core forgets it
then. With the channel server stopped first, a message is either on the screen
or unread, and both cancel the restart; one that arrives after the last check
was never acknowledged, so core delivers it again when the new channel joins.
What core never delivers twice (a sentence of a meeting transcript, a scheduled
dispatch) is covered by the checks too, but not in the last instant before the
end, and a transcript sentence the channel server holds back to join it with
the next one (1.5 s) is lost with it. Every restart of an agent loses those. Text somebody typed in the remote
terminal and has not sent is lost in the restart as well.

**An agent that stays `missing`.** No restart is better than a wrong one, so
whatever cannot be read counts as work. An agent stays `missing`, and is not
restarted, while it works, while a background shell runs, when its processes
cannot be read, and FOR GOOD when Claude has restarted one of its own processes
by itself (an MCP server that crashed) or runs an MCP server through a shell.
It also stays `missing` when the one restart did not help. Burrow's Doctor does
not restart it either: it reports it to a person, who restarts it from its
page. The state goes away by itself if the tools are listed later.

**Known limit.** If core lists the tools but cannot save that it did, an idle
agent gets one restart it did not need.

### When a pinned engine changes

- **Any of them:** `scripts/agent-start-outage-e2e.sh` in this repo starts all
  engines against a core that is away, restarts or fails only in part, and
  counts their Burrow tools. Its case 4b also shows that Claude Code still
  calls itself `(sdk-cli)` in `claude mcp list`: core uses that to tell such a
  listing from an engine's.
- **`CLAUDE_CODE_VERSION`:** run the measurement again. The 40 s above are more
  than twice the longest time a WORKING Claude's screen stood still. It starts
  the real Claude Code against a stand-in for its API, needs no login and no
  network, and refuses to run where a Claude config exists. In a throwaway
  container of the new image:

      docker build -t agent-host-measure .
      docker run --rm -v "$PWD/test:/opt/burrow/agent-host/test:ro" --entrypoint sh agent-host-measure -c '
        useradd -m measure
        exec runuser -u measure -- env HOME=/home/measure LANG=C.UTF-8 \
          bun /opt/burrow/agent-host/test/live/claude_idle.ts'

  It takes about 40 minutes. Name cases to run only those (`FIRSTTOKEN
  OVERLOADED`), run `FIRSTTOKEN` several times, and set `HOLD` for another
  length. Exit 1, or a line that starts with `LONG`: raise `QUIET_MS` to more
  than twice that time.

  Measured with 2.1.354 and reduced motion set, which is the quietest it gets:

  | What Claude was doing | Screen unchanged for at most |
  | --- | --- |
  | Waiting for a first token, up to 4 minutes (28 runs) | 16 s |
  | Waiting between retries, 529 and 503, with and without `retry-after` | under 1 s |
  | Thinking, or a long call to an MCP tool | 1 s |
  | A silent shell command for 65 minutes | 6 s |
  | A sub-agent running a silent shell command | under 1 s |
  | Compacting the conversation, up to 3 minutes | 1 s |
  | Nothing: the turn is over, a background shell runs | without end |

  The first row is most often 5 s; the 16 s are the time before Claude Code
  starts to show a clock. Without reduced motion that row is under 1 s too.
  The last row is why processes are looked at.

- **`CODEX_VERSION`:** run burrow-cli's `test/codex_live.test.ts` against the
  new Codex. A Codex agent's bridge waits for Burrow and restarts Codex by
  itself, and only that test asks a real one.

## Which model a Claude agent runs on (core task 01a29a85)

A resumed Claude Code session keeps the model it was on, so a new
`CLAUDE_CODE_VERSION` with a newer default model does not move an existing
agent by itself. At every start the runner decides `--model`
(`src/claude_model.ts`), in this order:

1. `ANTHROPIC_MODEL` is set (an agent on Burrow credits): no argument.
2. `ANTHROPIC_MODEL` is set in the `env` block of any Claude Code settings file
   below: that is somebody's choice, so no argument. In Claude Code 2.1.354 it
   beats a saved `model` in every file, and `--model` would beat it. An `env`
   that is not an object, or a value that is not a string, counts as a choice.
3. A `model` saved in a settings file is somebody's choice. The first of these
   that has one decides: `/etc/claude-code/managed-settings.json`,
   `<work dir>/.claude/settings.local.json`, `<work dir>/.claude/settings.json`,
   `~/.claude/settings.json`. It is passed as `--model <that value>`, because a
   resumed conversation otherwise stays on the model of its last turn and
   ignores a choice nobody has used yet. An alias (`opus`, `sonnet`, ...) so
   means today's release of that family. A full model id is passed only when
   it is in `KNOWN_MODELS` (`src/claude_model.ts`): the ids the pinned Claude
   Code knows and does not call retired or about to retire. Any other value is
   not passed.
4. Any of those files cannot be read or parsed: no argument.
5. Otherwise `--model default`: the agent follows Claude Code's default. This
   includes an agent on the install's starter allowance.

The rule is one line in the agent's journal at each start. To list the agents a
saved choice keeps on an Opus 5.5 id:

    journalctl -u 'burrow-agent@*' -g 'left alone \(claude-opus-5-5'

A line that also says `passed at launch` means the agent was started on that
model. The line names the file, says when the model came from its `env` block, and
gives the model when it is a plain Claude model name. Any other value reads
`unrecognised value`; nothing else in the file is printed.

- **When `CLAUDE_CODE_VERSION` changes**, read `KNOWN_MODELS` again from the new
  CLI and set `KNOWN_MODELS_VERSION`; a test fails until both match.
- **A saved id that is not passed** (`not one this host passes`) is up to Claude
  Code: a new conversation uses it, and a resumed one stays on the model of its
  last turn. Passing an unknown or retired id would make every turn of a
  resumed agent fail.
- To follow the default again, type `/model default` in the agent's terminal.
  That removes the saved `model`. An `ANTHROPIC_MODEL` in an `env` block has to
  be removed from its file.
- **Known limit:** a model picked for one session only, without saving it, is
  not visible to the host. That agent returns to the default at its next
  restart. Settings Claude Code gets from elsewhere (`managed-settings.d`, an
  organisation's remote settings) are not read either, their `env` included.
  An empty `ANTHROPIC_MODEL` in one file hides a lower file's value from Claude
  Code; the host still counts the lower one as a choice and passes nothing.
- **Enterprise logins:** by the 2.1.354 changelog, an Enterprise login may stay
  on Opus 5.5 until its administrator allows Opus 5.6, whatever the argument.
  Read the model an agent's next turn really ran on before calling it moved.

## Which mode a Codex agent runs in (core task 01a29beb)

The runner starts Codex with `burrow codex --no-session --sandbox
danger-full-access --approvals accept` (`CODEX_BRIDGE` in `src/runner.ts`), in
both capability profiles: Codex adds no sandbox of its own and every command
is approved. Nobody is there to approve one, so this is the same access a
Claude agent has. What separates agents is each agent's own Unix user. It is
also burrow-cli's default, and named here so a changed default there cannot
change how agents run.

This line in a Codex agent's journal is expected and not a fault:

    ERROR codex_app_server: Codex's Linux sandbox uses bubblewrap and needs access to create user namespaces.

Codex prints it as its app-server starts, on a machine that does not let the
agent's user create user namespaces (Ubuntu 24.04 by default). Naming the mode
does not make it go away: the bridge gives Codex the mode later, with each
thread. Measured with codex 0.162.0 in a container where
`bwrap --ro-bind / / true` failed for the agent's user: the line was there with
and without the two options, and the agent ran its shell command and replied
both times. Where bwrap works, the line does not appear.

Do not make the line go away by allowing user namespaces for bwrap. That opens
them to every local user, and the host does it only while an
`openai_compatible` agent is enabled (below).

## The sandboxed harness: `openai_compatible` (core task 01a2337d)

An `openai_compatible` agent runs the pi coding agent (pinned in
`versions.env`, installed with `--ignore-scripts`, its third-party notices in
`/usr/local/share/doc/burrow-agent-host/`) against an OpenAI-compatible
endpoint the owner chose. It is the one native agent with a real boundary:

- **User**: `agent-<short id>` in group `burrow-sandboxed`, which has no
  sudoers entry; never in `burrow-agents`. The drop-in sets
  `NoNewPrivileges=yes` and stops (no restart loop) on exits 2, 3, 4 and 5.
- **Two processes** (`src/pi_runner.ts`): burrow-cli's bridge, `burrow pi
  --no-session`, runs OUTSIDE and holds the runtime token and the endpoint
  key; the engine runs INSIDE `bwrap` (`src/sandbox.ts`) with every namespace
  unshared (network included), `--disable-userns`, `--die-with-parent`,
  `--new-session`, no capabilities and no_new_privs.
- **Mounts**: read-only `/usr`, `/lib*`, `/bin`, `/sbin`, the CA bundle and a
  generated `/etc/passwd` + `/etc/group`; tmpfs `/tmp` and `$HOME`; the work
  dir read-write at `/workspace`; the bridge's socket dir at `/run/burrow-pi`.
  `/etc/burrow-agents`, `/home`, the host's `/run` and `/proc` and every other
  agent are not there.
- **Network**: only `lo`. The engine reaches its model and this install's MCP
  through the bridge's `model.sock` and `mcp.sock` only.
- **Fail closed**: before the bridge starts, the runner runs a self-test in
  the same sandbox (bwrap starts, `/etc/burrow-agents` absent, only `lo`,
  no_new_privs set, a TCP connect to the endpoint's own address fails). A
  failure is reported as `crashed` with detail `sandbox_unavailable: <why>`,
  also in the daemon's log, and the agent is not started.
- **The sandbox script** (`src/sandbox_exec.ts`) is what the bridge executes to
  start the engine: `/etc/burrow-agents/<id>.sandbox-exec`, `root:burrow-sandboxed`
  0550, paths only. The daemon writes it at every start, and at boot for an
  agent that is up; the agent's user can run it and not change it. It is not
  under `/run`, because Ubuntu 24.04 mounts that `noexec`. A stop removes it.
- Its env file holds only `BURROW_AGENT_ID`, `BURROW_AGENT_HARNESS`,
  `BURROW_MCP_URL` (this install's own), the endpoint's URL and model, and
  the key. `agent.check_auth` answers from the bridge's status file; "Recent
  output" is the bridge's journal, scrubbed with the endpoint rules (`src/pane.ts`).

bwrap needs user namespaces. In the `contained` profile that means the
agent-host container must be able to create nested ones (see
`test/isolation/` for what was measured); on a `full_machine` Ubuntu host
with `kernel.apparmor_restrict_unprivileged_userns=1` the agent host grants
`userns` to `/usr/bin/bwrap` with an AppArmor profile (`src/apparmor.ts`).
That profile lets every local user create user namespaces through bwrap, so
it exists only while an `openai_compatible` agent is enabled on the host: it
is written and loaded on the start that enables one, and unloaded and removed
at boot or on the start that leaves none. The installer does not write it.

Environment: `BURROW_CORE_URL`, `AGENT_HOST_TOKEN`, and `AGENT_HOST_PROFILE`
(`full_machine` or `contained`). The profile is reported to core as is, and
core does not branch on it.

## Capability profiles (stage 3)

The profile is install config, chosen once (`[agents] profile` in the install
manifest, deployment/schema/install-manifest.md) and realised by packaging.
Both profiles run the same daemon, the same `burrow-agent-host.service`, the
same `burrow-agent@.service` template (packaging/), the same sudoers grant and
the same tools at the versions in `versions.env`, installed by
`packaging/install-tools.sh`. Node comes from nodejs.org, not apt, because
Claude Code 2.x needs node 22 and neither Debian bookworm nor Ubuntu noble
ships it.

- **full_machine** (VMs we provision): the daemon is a root systemd service on
  the HOST, so an agent's `sudo apt-get install` and `sudo systemctl` act on the
  real machine. burrow_install renders it into cloud-init user-data; at first
  boot a setup unit copies `/opt/burrow/agent-host` out of this image and runs
  `install-tools.sh`. Agents reach core at the install's public URL through
  Caddy, like a federated agent.
- **contained** (shared hosts such as the root install on test-host): this directory's
  `Dockerfile`, a systemd-init image (systemd is PID 1; podman's systemd mode).
  Agents use the same `sudo systemctl`, `systemctl --user` and `crontab` as on
  full_machine. The container joins ONLY the agents network, created with
  `isolate=strict`; core-platform joins both. Measured on test-host
  (`test/contained/reachability.sh`): the agent host reaches core-platform:4000
  and the internet, and not Postgres, by name or by address. With
  `isolate=true` or no isolation it DOES reach Postgres by address, because
  `true` only separates networks that both set it. `/home` is a volume; an
  image update re-creates each agent's user with the uid that owns its home.
  Packages an agent installs live in the image layer and go with an update.

**Isolation limit (option A).** An install is one trust group. Per-agent users
stop accidental crossing, not malicious crossing. On full_machine an agent
with sudo is root over the WHOLE install: other agents' homes, env and tokens,
and core-platform's secrets.env and Postgres through docker. On contained an
agent is root over the agent container (every agent's home), and not over the
host or Postgres, because under rootless podman container root is not host
root.

The image is pushed by CI (`build-and-push-agent-host`) as
`ghcr.io/getburrowing/burrow-agent-host:latest` and `:<sha>`, and under its
pre-rename name `suite-agent-host` (GHCR and Docker Hub) for hosts installed
before the rename, only when a push to main changes `services/agent-host/**`,
because every push restarts every agent on an `AutoUpdate=registry` host.

## Operator login

An install opts in with `[agents] login = "operator"` in its manifest (the
default is `api_key`). The installer renders that into core's env as
`NATIVE_AGENT_LOGIN=operator`. In this mode core sends no API key in
`agent.start`, even when one is saved, and does not read the Vault for it.
The agent's pane stops at Claude Code's own login screen and waits for a
person.

A person with shell access to the machine attaches to the agent's pane and
logs in there. Exec into the agent-host container, become the agent's user
with its tmux dir, and attach to its session:

    docker exec -it <agent-host container> \
      runuser -u agent-<12 hex> -- \
      env TMUX_TMPDIR=/run/burrow-agents/<agent id> \
      tmux attach -t suite-agent

Use `podman exec` where the install runs podman. `<agent id>` is the agent's
full id and `<12 hex>` is its last 12 hex characters. On `full_machine` there
is no container, so run the `runuser` line on the host. Detach with `Ctrl-b d`
and leave the session running.

Claude Code shows its login URL in that pane. The person opens it, and then
types the code into Claude Code's own prompt in the attached pane. Burrow
never sees the code or the URL: the host passes core only the login step's
name, and "Recent output" stays withheld while a login screen is up
(`src/pane.ts`).

## Full root (opt-in)

Off by default (`[agents] full_root = false` in the install manifest). Core is never
given the container-runtime socket; when the install turns this on, the HOST holds it and
acts on core's `host.admin` command (restart, deploy or rollback of a compose service).

- `contained`: the render mounts exactly one socket (`/var/run/docker.sock`) into this
  container and sets `AGENT_HOST_FULL_ROOT=true`. Nothing is mounted otherwise.
- `full_machine`: no mount (the host is already root); the host env file gets
  `AGENT_HOST_FULL_ROOT=true`.
- The hello carries `full_root`. With it off, `host.admin` answers `requires_full_root`
  and the socket is never touched. `host.env_names` returns the NAMES in an agent's env
  file, never values.

The `admin_rpc` tool evaluates code in the running core release. That is a shell inside
core and is NOT gated by `full_root`; the key governs only the runtime socket.

## Hosts installed before the rename

At start, before it takes any command, the daemon adopts agents a
pre-rename host runs as `suite-agent@<id>` (`src/legacy.ts`): it writes the
`burrow-agent@<id>` drop-in, moves `/etc/suite-agents/<id>.env` to
`/etc/burrow-agents/` (mode and owner kept), runs one `systemctl
daemon-reload`, stops and disables `suite-agent@<id>`, and enables and starts
`burrow-agent@<id>`. A `suite-agents` group with no `burrow-agents` beside it
is renamed with `groupmod -n`, which keeps the gid. A second start finds
nothing to adopt and runs no command.

## Tests

These run on test-host, never on build-host:

    bash test/isolation/run.sh <path to this directory>
    bash test/contained/reachability.sh <agent-host image> [strict|true|none]

It builds a throwaway systemd-init image and runs `bunx tsc --noEmit`, the
unit tests and the isolation test (`AGENT_HOST_ISOLATION=1`) as root inside a
container. The isolation test proves that one agent's uid cannot read another
agent's home, credentials, env file or tmux socket, with the owner reading
each one as the positive control. It also checks that no token appears in any
spawned argv or any process command line. Everything is named with the task id
and removed on exit.
