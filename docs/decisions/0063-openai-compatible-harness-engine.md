# ADR 0063: The `openai_compatible` Harness and the Engine Behind It

- **Status:** Accepted
- **Date:** 2026-12-01
- **Owners:** Team
- **Task:** 01a2337d-af94-7000-a9d6-c25563b559df (stage 1: this record and the core changes;
  stage 2: the burrow-cli bridge; stage 3: the per-agent sandbox in the agent host; stage 4: the
  Connect your AI, Control Center and doctor surfaces).
- **Related:** [ADR 0007](0007-agent-runtime-architecture.md) (agent runtimes).

## Numbering

0059 is taken twice on open branches and 0062 is claimed by an open plan, so this record is
0063. It was free on `main` and on every `origin/task/*` branch when this file was committed.
Cite it by filename.

## Context

An install-managed (native) agent must name a harness, and until this task the only valid ones
were `claude_code` and `codex`. Both need a frontier provider: an Anthropic key or subscription,
or a ChatGPT account. An owner with a model served on their own network, or any other
OpenAI-compatible chat-completions endpoint, had no way to run Burrow on it.

Two engines could implement a third harness:

- **dsh**, the DeepSeek Harness, `@deepseek-ai/dsh@0.1.1-rc.2` (the version burrow-cli pins
  today for its `deepseek` verb).
- **pi**, the pi coding agent, `@earendil-works/pi-coding-agent@1.7.0`.

## Decision

1. **One harness name, `openai_compatible`.** It joins `AgentRuntime.valid_harnesses/0`. The
   engine that implements it is an agent-host image detail, pinned in
   `services/agent-host/versions.env`. No runtime row ever names a vendor or an engine, so the
   engine can change without a migration or a rename.
2. **The engine is pi, driven over `--mode rpc`** by a burrow-cli bridge (stage 2). The
   measurements below are why. None of the falsifiers that would have flipped the pick to dsh
   fired.
3. **The endpoint is per-install data, never code.** It is stored on the runtime as
   `metadata["endpoint"] = %{"base_url", "model"}`. The changeset accepts only an http(s) URL
   with a host and no userinfo, plus a non-blank model id. The `agent.start` push carries it as
   `endpoint`. The endpoint key is stored in the Vault (slug `openai-compatible-endpoint-key`,
   scope the agent). It reaches the host only as the `OPENAI_COMPATIBLE_API_KEY` env entry,
   never in `files` and never in `endpoint`. Claude Code and Codex start payloads are unchanged,
   byte for byte. A test compares them against goldens recorded on `main`.
4. **Default tools are exactly `read bash edit write`, named explicitly** (`--tools
   read,bash,edit,write`). There is no web, sub-agent, jobs or PowerShell tool. The bridge never
   relies on the engine's implicit default, because the engine's own `defaultTools` setting can
   change that default. The MCP module profile is `AgentRuntime.default_tool_profile/0`.
5. **Hosted (credit-plan) installs are not offered this harness yet.** The usage gateway serves
   only the `anthropic_messages` and `openai_responses` wires. Metering chat completions needs
   a new wire, which is separate work. `AgentUsage.harness_for/1` maps no wire to
   `openai_compatible`, and `AgentHost.login_gate/2` answers `:unsupported_harness`, because
   the harness has no login.

   **Amended 2026-12-22 (task 01a29ad3).** Hosted installs are offered this harness for one
   wire: Google's own generateContent API (`gemini_generate_content`), metered on Burrow
   credits. Not chat completions: over Google's OpenAI-compatible endpoint the engine drops
   Gemini's thought signatures, and a Gemini 4 function call sent back without them is
   refused.
   - `AgentUsage.harness_for/1` maps that wire to `openai_compatible` while the connected agent
     host lists the feature `gemini_wire` in its hello. Only a `full_machine` host does. The
     reconciler starts no such agent on any other host, because an older one ignores the wire
     and runs the wrong one: the agent reads `stopped`, detail `host_outdated`, and starts by
     itself once a host that can run it connects.
   - The start's `endpoint` is core's own relay plus `api: "google-generative-ai"`, worked out
     at each start and never saved. The only credential in it is the agent's `brk_` relay key,
     as `OPENAI_COMPATIBLE_API_KEY`. An owner's own endpoint agent is started exactly as before.
   - The relay is `POST /api/agents/llm/google/v1beta/models/<model>:streamGenerateContent`
     (docs/features/metered-agents.md).
6. **A runtime row is safe to print.** `AgentRuntime` derives `Inspect` without
   `auth_token_hash`. An rpc error path once printed a row with its hash into an operator
   session. Printing a row raw is now structurally safe.

## Measurements

Each engine was measured in a throwaway container built FROM the agent-host image (Node 22.23.3),
with no network. Each ran against a stub OpenAI-compatible server on loopback that can emit a
`reasoning_content` field, inline `<think>` text and a tool call, and can be stopped. A stub MCP
server over streamable HTTP refused any request without the right bearer. No engine was pointed at
a real model for these measurements. Both engines were installed with `--ignore-scripts`. The
container, image and volumes were removed afterwards.

| | pi 1.7.0 | dsh 0.1.1-rc.2 |
|---|---|---|
| Top-level licence | MIT | MIT |
| Full installed tree | 123 packages: MIT 60, Apache-2.0 38, BSD-3-Clause 13, ISC 6, BlueOak-1.0.0 4, Unlicense 1, 0BSD 1. None non-permissive, none missing | 453 packages: MIT 359, Apache-2.0 62, BSD-3-Clause 16, ISC 10, BSD-2-Clause 2, Python-2.0 1, 0BSD 1, plus `@img/sharp-libvips-linux-x64` LGPL-3.0-or-later and `@img/sharp-wasm32` Apache-2.0 AND LGPL-3.0-or-later AND MIT |
| Installed size (`node_modules`) | 164 MB | 282 MB |
| Direct dependencies | 22, all exact pins | 62, none exact; 54 are caret ranges on prerelease versions |
| Reproducibility, measured | every direct dep installed at the version named. No shrinkwrap ships; 205 transitive range specs, so the image must commit its own lockfile | 8 of 62 direct deps resolved above the version named (for example `@deepseek-ai/cordis` ^4.0.1 to 4.1.0, `cordis-plugin-hmr` ^1.0.16 to 1.1.0). **The tree as resolved today (npm and bun alike) does not boot `--profile headless`**: "user patch-layer watching requires the Cordis HMR service". With those 8 pinned back to the versions named, it boots |
| npm install time | 4 s | 6 min (bun: 4 s) |
| One unattended turn against the stub | yes: `--mode rpc --no-session`, one `prompt` record, `bash` tool call executed, final text returned, `agent_settled` emitted, process stays up for the next turn | yes, with the pinned tree: `--profile headless` one-shot, bash ran, final text on stdout, process exits |
| Tools offered by default | `read bash edit write` (also with no `--tools`) | 26: including `web_search`, `subagent`, `subagent_fork`, `job_kill`/`job_list`/`job_output`, `workflow`, `ralph`, `send_message` |
| Every built-in tool | `--tools '*'`: read, bash, powershell, edit, write, grep, find, ls, codemode, tool_search. No web or sub-agent tool exists | web and sub-agent tool packages are part of the tree |
| How tools are selected | `--tools` explicit allowlist on the argv | plugin composition in a YAML patch (not narrowed in this measurement) |
| Where `reasoning_content` lands | a separate `thinking` content block; the text block holds only the answer | not on headless stdout (the answer only) |
| Inline `<think>…</think>` | passed through inside the text | passed through inside the text |
| Endpoint unreachable | turn ends `stopReason: "error"`, "Connection error.: connect ECONNREFUSED"; process stays up | exits 1 after 16 s with `dsh: TRANSPORT: Connection error.` |
| Invalid config with a planted canary key | `models.json` malformed, unknown `api`, and an `mcp.json` with `type: "sse"`: the canary appeared in 0 of 12 captured output files (`--list-models` and an RPC turn each). A `models.json` with a trailing comma was still accepted, and its key went only to the configured base URL, as a bearer | the canary was printed by `--dump-config`, dsh's own config dump; it was not in the stdout or stderr of the failed turns |
| MCP streamable HTTP with a bearer header | yes: `mcp.json` `url` + `headers.Authorization: "Bearer ${MCP_TOKEN}"`; initialize, tools/list, tools/call all carried it; a wrong token got 401 and its tool was not offered; the token was not printed. Default MCP exposure is `codemode` (a scripting tool); `"exposure": "direct"` declares the tool to the model | yes: `dsh-mcp-client` `transport: streamable-http`; initialize, tools/list, tools/call carried it; a wrong token fails the boot (`failOnStartupError`) |
| Headers sent to a custom base URL | `user-agent: pi/1.7.0 (…)` and the SDK's `x-stainless-*`; nothing identifying the user | `user-agent: deepseek-harness/0.1.1-rc.2 (…)` and `x-stainless-*`. No anonymous user-id header reached the custom base URL on the `dsh-llm-pi-ai` route |
| Model layer | `@earendil-works/pi-ai` 1.7.0 | `@deepseek-ai/dsh-llm-pi-ai`, which depends on `@earendil-works/pi-ai` ^0.82.1 |

Read from the engines' own documentation, not measured here:

- **Confinement.** pi confines nothing. Its `docs/security.md` says tools run with the permissions
  of the account that started it. dsh ships a local sandbox (`dsh-sandbox`, bubblewrap and
  Landlock packages in its tree) and a user-approval seam. That is a genuine point in dsh's
  favour. It does not change the pick, because stage 3 puts the boundary outside the engine, so
  the engine's own sandbox would only be a second layer. It also does not move the other
  isolation model: Claude Code and Codex agents stay in `burrow-agents` with passwordless sudo.
  Two isolation models therefore coexist on purpose. The sandboxed one is the newer and stricter
  of the two. Moving the other harnesses into it is a separate decision.
- **Sessions.** pi `--session-id <id>` creates or resumes a session by id in the working folder.
  The stage 2 bridge can keep one session per space across restarts. The dsh federation plugin
  keeps one session per space only for the life of the process. Stage 1 sets
  `restart_resumes?/0` to false: the bridge starts with `--no-session` until stage 2 measures
  resume.
- **Endpoint compat flags.** pi auto-detects several compat defaults from the provider URL (for
  example `thinkingFormat`). A local address matches none of them, so the bridge should set the
  compat flags explicitly in `models.json`. The stub's loopback URL needed none for the shapes
  above.

## Falsifiers, and why none fired

The pick would have flipped to dsh if any of these had held for pi:

- pi cannot complete an unattended RPC turn against the stub. It did, with a tool call.
- pi cannot speak MCP over streamable HTTP with a bearer header. It did, and refused a wrong
  bearer.
- pi's full tree carries a licence that forbids redistribution. Every licence in it is permissive.

## Consequences

- The bridge (stage 2) owns the reply path. The engine is given no reply tool, so one reply per
  turn holds by construction, not by a plugin's discipline. The bridge strips inline `<think>`
  and drops `thinking` blocks before posting. It sets `exposure: "direct"` on the install's MCP
  server.
- The agent-host image (stage 3) pins pi exactly and commits a lockfile for its tree. It ships
  the tree's licence notices, which MIT, BSD-3-Clause and BlueOak all require.
- If pi is ever replaced, only the image, the bridge and the paths in
  `Platform.Agents.Harness.OpenaiCompatible` change. Rows, the harness name and the start
  payload stay.
- dsh's floating prerelease tree is a maintenance risk for the burrow-cli `deepseek` verb too.
  Resolved today, it does not boot headless.

## The bwrap AppArmor profile (stage 4)

The per-agent sandbox runs the engine under bwrap, which needs user namespaces. Ubuntu 23.10
and later (`kernel.apparmor_restrict_unprivileged_userns=1`) gives an unconfined program a user
namespace without capabilities unless an AppArmor profile grants `userns`.

- **What it grants.** The profile `burrow-bwrap` attaches to `/usr/bin/bwrap`, runs it
  unconfined and adds `userns`.
- **To whom.** Any local user can run `/usr/bin/bwrap`, so in effect it lets every local user,
  not only the sandboxed agent, create user namespaces through bwrap.
- **Why.** Without it, bwrap cannot set up its uid map on those hosts. The sandbox then fails
  its self-test and the agent reports `sandbox_unavailable`.
- **Scope.** The agent host writes and loads the profile (`services/agent-host/src/apparmor.ts`)
  only on a `full_machine` host, and only while an `openai_compatible` agent is enabled. An agent
  counts as enabled when an env file names that harness. The profile goes in on the start that
  enables one. It is unloaded and removed at boot, or on the start that switches the last such
  agent to another harness. A host that never runs one is left as it was, and the installer no
  longer writes it.
- **Where it is not written.** A host whose kernel does not restrict user namespaces never gets
  it.

A contained install (the agent host in a container) does not get this harness. Its default
container flags make the sandbox self-test fail closed (`sandbox_unavailable`). Control Center
and the doctor say so, with the reason, and the flags that would change it are not applied.
