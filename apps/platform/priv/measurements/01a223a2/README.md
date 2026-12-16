# Meetings rig kit (task 01a223a2)

A review rig, on the shared build host, for the meeting fallbacks: a dev media server, a stub
model, a recognizer stub and a voice spy. It makes every e2e case of task
01a223a2 runnable inside the known limits:

- headless Chrome has no working speech recognizer and no voices;
- the proof VM publishes only https and ssh, so it carries no call media;
- the proof VM's identity provider is passkey-only, with no scripted sign-in
  (task 01a224e4-c99f-7000-9aff-b42050870014).

**Inert in the release.** `priv/` rides in the release image, like the other
`priv/measurements/` kits, but nothing in the app loads, links or runs these
files. They run only on the rig host, by hand.

No product or vendor name is written in prose here. Identifiers the code
already uses (the `LIVEKIT_*` env names, the webhook route) appear as they
are, and the media images are derived from the installer's pin.

## Files

| File | What it is |
| --- | --- |
| `rig.sh` | `media-up`, `wire`, `stub-up`, `chrome-up`, `rpc`, `down`. Every container is named `rig-01a223a2-*`. |
| `stub_model.py` | Standard-library chat-completions server: `GET /v1/models`, `POST /v1/chat/completions` (streaming and not), one fixed sentence. `--fail` answers 503, `--hang` never answers. No key; it rejects nothing. Its `/v1/models` alone is also a stub speech endpoint for the readiness probe. |
| `cdp_stubs.js` | Page script for `Page.addScriptToEvaluateOnNewDocument`: the recognizer stub (`window.__rig.recognizer`), the `speechSynthesis.speak` spy (`window.__spoken`) and the synthesis-unavailable switch (`window.__rig.synthesis.unavailable`). |
| `transcriber_sim.sh` | `join <room>`, `say <room> <text> [<user_id>]`, `leave`: a transcriber participant through the real signed webhook, and primary segments through `POST /api/meetings/segments`. |

## Rules (the rig host is shared)

- Run every command ON THE RIG HOST, in the FOREGROUND, as its build user.
- Only named containers (`rig-01a223a2-*`). `rig.sh` checks each port is free
  before it binds, and refuses if not.
- Never print the media key pair: `rig.sh media-up` writes it into
  `$RIG_DIR` (default `~/rig-01a223a2`, mode 700) and nothing echoes it.
  `MEETING_AGENT_TOKEN` exists only inside the dev BEAM's VM; `say` reads it
  there by NAME and pipes it straight into curl's header input.
- Never `podman inspect`; filter `ps` to your own containers.
- Teardown removes only what this rig created, and untags only the images it
  pulled (recorded in `$RIG_DIR/pulled-images`).

## Recipe

Set these once per shell (values from step a):

```bash
export DEV_CONTAINER=dev-platform-<worktree>
export DEV_PORT=<port spawn printed>
export RIG_HOST_IP=<the rig host's LAN address>
KIT=<the synced copy of the worktree on the rig host>/apps/platform/priv/measurements/01a223a2
```

### (a) The branch's dev server, proved live

Spawn the branch's per-worktree dev BEAM with the e2e rig skill's spawn script
(the e2e rig skill in the skills catalog names the hosts), from a
worktree at the branch tip. Read the port it prints. Then
prove the UI is live before measuring anything:

```bash
curl -sI http://$RIG_HOST_IP:$DEV_PORT/assets/js/app.js | head -1   # 200
```

and, in a page, `typeof window.liveSocket !== "undefined" && liveSocket.isConnected()`.

### (b) Dev media server, wired to the dev server

```bash
$KIT/rig.sh media-up     # ports 7880 tcp, 7881 tcp, 7882 udp must be free
$KIT/rig.sh wire         # inside the dev VM: media url and key pair, MEETING_AGENT_TOKEN
```

`media-up` generates a per-run key pair, starts the media server image the
installer pins (`deployment/installer/burrow_install/registry.py`) on host
networking, and points its webhook at
`http://$RIG_HOST_IP:$DEV_PORT/api/webhooks/livekit`, signed with that pair,
so transcriber joins and leaves reach `ServiceState.transcriber_present/2`.
`wire` sets the dev VM's `:livekit` app env and `MEETING_AGENT_TOKEN` inside
that VM (a dev BEAM restart forgets both; run `wire` again). The media url it
sets is `ws://host.containers.internal:7880`: inside the dev container the rig
host's LAN address is the container itself, and that name is the host. The
rig's Chrome (step d) maps the same name to the host's loopback.

### (c) The stub model as the install's Burrow and the intent model

```bash
$KIT/rig.sh stub-up                 # or: stub-up --fail / stub-up --hang
$KIT/rig.sh rpc '
  import Ecto.Query
  alias Platform.{Repo, Agents.Agent, Agents.AgentRuntime}
  # A freshly created dev database has no user yet: the rig makes its own.
  owner = Repo.one(from u in Platform.Accounts.User, order_by: [asc: u.inserted_at], limit: 1) ||
    Repo.insert!(%Platform.Accounts.User{email: "rig-owner@example.com", name: "Rig owner",
      oidc_sub: "rig-owner"})
  runtime = Repo.get_by(AgentRuntime, runtime_id: "rig-01a223a2-burrow") ||
    Repo.insert!(%AgentRuntime{owner_user_id: owner.id, status: "active",
      runtime_id: "rig-01a223a2-burrow", display_name: "rig burrow", managed_by: "install"})
  attrs = %{name: "Burrow", status: "active", kind: "external", endpoint_kind: "openai_compat",
    base_url: "http://host.containers.internal:18080/v1", model: "rig-stub", runtime_id: runtime.id}
  agent = case Repo.get_by(Agent, slug: "burrow") do
    nil -> Repo.insert!(Agent.changeset(%Agent{}, Map.put(attrs, :slug, "burrow")))
    a -> Repo.update!(Agent.changeset(a, attrs))
  end
  Repo.update!(Ecto.Changeset.change(runtime, agent_id: agent.id))
  {:ok, _} = Platform.Roles.set_override("meetings.intent_classify", agent.id)
  Platform.Meetings.Readiness.Cache.clear()
  inspect({Platform.Meetings.OnDeviceVoice.answerable?(agent), Platform.Meetings.AssistantFallback.backup_status() |> elem(0)})
'
```

It should print `{:ok, :ok}`: `OnDeviceVoice.answerable?/1` is `:ok` and the
meeting assistant's text backup resolves. For the provisioned speech case,
declare the stub's `/v1/models` as the primary speech endpoint through the
dev container's `MEETINGS_STT_*` names (respawn with `EXTRA_ENV`).

### (d) Two people in their own CDP targets, with fake media

```bash
$KIT/rig.sh chrome-up    # two Chromes: person A on 127.0.0.1:19222, person B on :19224
```

From the machine that drives CDP, tunnel to it with its own ssh process
(`ssh -f -N -o ControlMaster=no -L 127.0.0.1:<p>:127.0.0.1:19222 <user>@<rig host>`).
One person per Chrome: a second browser context inside one headless Chrome
hangs after it joins a call, so `chrome-up` starts `rig-01a223a2-chrome`
(person A, port 19222) and `rig-01a223a2-chrome2` (person B, port 19224),
each with its own profile. In each, create your own target
(`Target.createTarget`, never an index into `/json/list`), install
`cdp_stubs.js` in each with `Page.addScriptToEvaluateOnNewDocument`, then
sign each in: `http://127.0.0.1:14033/dev/login?as=a` and `?as=b` (the
loopback forward `chrome-up` starts; see below).
Never index into `/json/list`: other agents share Chrome instances on the rig host.
Camera and microphone need a secure context, and the dev server's plain-http
LAN origin is not one, so `chrome-up` also starts `rig-01a223a2-devproxy`, a
loopback forward from `127.0.0.1:14033` to the dev server. Pages loaded
there have `navigator.mediaDevices` with the fake camera and microphone.

Drive the transcriber with `transcriber_sim.sh join|say|leave` and the room
name `space-<space uuid>`. Read the state words with
`curl -s http://$RIG_HOST_IP:$DEV_PORT/health`.

### (c2) Classifier check: the stub answers the REAL prompt

The core test `rig_stub_classifier_contract_test.exs` checks the stub's
marks against the rendered prompt everywhere, and runs the stub end to end
only where `python3` exists. This is that end-to-end half, in the dev
server's own VM, against the running stub: the real prompt, the production
provider call, the classifier's own parser.

```bash
$KIT/rig.sh rpc '
  alias Platform.Meetings.IntentClassifier
  agent = %Platform.Agents.Agent{base_url: "http://host.containers.internal:18080/v1", model: "rig-stub"}
  for text <- ["Burrow, what should we ship first?", "Let us move on to the budget."] do
    {prompt, roster} = IntentClassifier.render_prompt(text, "Ada")
    {:ok, d} = IntentClassifier.decide(%{provider_module: Platform.Agents.Providers.Ollama,
      agent: agent, prompt: prompt, chunk_text: text, room_id: "rig-check", roster: roster})
    {text, d.intent, d.target_role}
  end |> inspect()
'
```

It should print `open_question` for the first and `off_topic` for the second.

### (e) Teardown

```bash
$KIT/rig.sh down                                    # rig containers, run dir, pulled images
# then the skill's teardown script for <worktree>: the dev BEAM and its own database
```

Close your own CDP targets and your ssh tunnel. Remove nothing you did not
create.

## Checks

```bash
python3 -I -m py_compile stub_model.py
node --check cdp_stubs.js
bash -n rig.sh && bash -n transcriber_sim.sh && shellcheck -x rig.sh transcriber_sim.sh
ruff check stub_model.py
```
