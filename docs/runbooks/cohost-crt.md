# Meeting cohost CRT display

On an install with a cohost profile, **CRT face** appears on an existing voice
participant's meeting tile. Join the meeting normally, enable its call audio, then open that
participant's CRT face and choose Full screen. Escape leaves full screen;
Back to call closes the display. Existing meeting controls own microphone,
speaker, agent invitation, mute and stop. No second meeting connection or audio
output is created. An external display can mirror this browser window; physical
monitor/adapter testing remains necessary.

The face is a centered square with overscan padding. Its mouth measures only the
selected participant's currently playing, unmuted audio track. Host speech does
not drive it. Muted, ended or detached audio closes the mouth. Room disconnect
clears the analyser; closing the display releases its WebAudio context and timer
without stopping the shared remote track. Blink is decorative; mouth motion is
audio-driven. "Ready" means the voice participant exists, not proof that STT or
the model is listening. This increment does not claim a thinking-state signal.

## The install's cohost profile

The cohost is install data, not core code. Each install has at most one
profile, a row in `meeting_cohost_profiles` with three fields:

- **Name**: the install's own name for its cohost, at most 40 characters.
  Core adds the word "cohost", so the name must not contain it. The meeting
  button reads `<Name> cohost on` / `<Name> cohost off`, with accessible
  name `<Name> cohost`.
- **Persona**: prose instructions for the agent's personality.
- **Briefing**: prose context for the next session. The voice worker
  receives it as `cohost_profile["episode_brief"]`.

Persona and briefing are both required: the voice worker ignores a profile
unless both are set.

**With no profile, the install offers no cohost.** The meeting People rail
shows no cohost button and voice tiles show no **CRT face** control. A fresh
install starts this way.

### Setting the profile

- **Admin panel**: a root admin sets, edits or removes the profile at
  `/admin/meeting-cohost`. Every write re-checks root admin. Open meetings
  pick up the change without a reload.
- **Import at boot**: stage a JSON file on the host and set
  `COHOST_PROFILE_IMPORT_PATH` to its path before the deploy:

  ```json
  {"name": "<Name>", "persona": "<persona prose>", "episode_brief": "<briefing prose>"}
  ```

  On boot, `Platform.Meetings.CohostProfiles.import_from_env/0` imports the
  file once, and only when no profile exists yet, so it never overwrites an
  admin's edits. The log records the outcome and the profile name, never
  the persona text. Use this to upgrade an install that already offers a
  cohost without a window in which the button disappears.

Keep persona files out of this repository: core is the open-source
distribution, and an install's persona is that install's data.

### Using it

With a profile set, enable **<Name> cohost** in the meeting People rail,
then invite an existing voice-capable agent using the normal invitation
control. The meeting invitation plumbing carries `mode: "show_cohost"` and
`cohost_profile` (`persona`, `episode_brief`) to the existing voice worker,
whose instruction builder keeps the profile through context updates. The
toggle applies to subsequent invitations on that page; it does not restart
an agent already in the room. Ordinary invitations keep their existing
instructions. This uses the deployment's existing LiveKit voice dispatch
target and speech/model configuration, not a separate local backend.

## Verification so far

- Existing voice-worker unit suite: 260 passed, 6 live-infrastructure cases
  deselected. That does not establish live backend readiness.
- Face and waveform JavaScript: 24 passed.
- Meeting voice session, agent tile and face component: 57 passed on an isolated
  test database. LiveKit was stubbed, not a live provider session.
- A browser fixture exercised a real generated WebAudio track, mouth movement,
  host isolation, mute, disconnect, close/reopen and resource cleanup. It is
  audio-visual mechanism evidence, not a live human conversation.
- Application compiled with warnings-as-errors after rebuilding damaged cached
  dependency artifacts.

No hosted demo URL or real conversation latency is established by these checks.
The development shell has no configured LIVEKIT_URL/key/secret or MVA speech,
model and authenticated MCP endpoints. Use the existing configured voice-worker
deployment for live qualification; do not invent defaults, copy credentials into
source or treat fixture audio as a successful conversation. Remaining delivery:
authenticated show operator flow, deployed compatible worker, actual addressed
conversation and interruption/mute testing, and a studio audio/CRT check.
