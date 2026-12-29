// The in-call strip's half of the iOS app's NATIVE call (task 01a2ba9f
// stage 2), for a page with no call client mounted: /tasks, /calendar, a
// chat other than the call's. Built into the `meeting_bar_native` island
// (js/meeting_bar_native_island.js), NOT app.js, and fetched by
// hooks/meeting_bar.js through lib/load_island.js only inside the app.
//
// Inside the app the call is the plugin's own (CallKit + the LiveKit Swift
// SDK): there is no web Room. `meeting_client.js` normally reports it, but
// it goes with its element, so on these pages nothing heard the call and
// the strip's Mute asked nobody and its Leave left only the server's roster
// while the phone stayed in the call with its mic live. Here the strip talks
// to the plugin itself:
//
//   * watch: a LIVE call's CONFIRMED mic/camera now and on every change
//     (`mediaChanged`: the call screen, Control Centre, AirPods, the host);
//     nothing at all while the phone has no call (`liveCall`);
//   * toggleMic: `setMuted`, shown pending until the call confirms;
//   * leave: `leave()`, which ends the native call.
//
// Every report is `meeting_bar_native` to the shell. A mic the call does not
// report is sent as null, which the strip shows as "Microphone status
// unavailable": never a guess. Where a call client IS mounted it owns all of
// this, so each report checks at event time and stands back.

// meeting_client.js's NATIVE_MUTE_TIMEOUT_MS (not imported: that module is
// app.js's, and this island must carry no state of its own copy).
export const MUTE_TIMEOUT_MS = 3000

export function plugin(win) {
  const plugins = win && win.Capacitor && win.Capacitor.Plugins
  return (plugins && (plugins.BurrowMeetings || plugins.SuiteMeetings)) || null
}

const bool = (v) => (typeof v === "boolean" ? v : null)

const clientMounted = (doc) =>
  !!(doc && typeof doc.getElementById === "function" && doc.getElementById("meeting-client"))

// Whether `state()` shows a LIVE native call (Moore's review of task
// 01a2ba9f). The strip shows in the app whenever the person is in a call on
// ANY device, and with no call on the phone the plugin still answers
// (`phase: "idle"`, `mic: false`: the app's CallState): read as a mic, that
// was a confirmed "off" broadcast to the computer's strip over a live mic.
// Live = a `meetingId` and a phase that is neither idle nor ended. An older
// build that sends no `phase` is unknown, which is not live either, and
// never an "off".
export function liveCall(state) {
  if (!state || typeof state.phase !== "string") return false
  const { phase, meetingId } = state
  if (phase === "idle" || phase.startsWith("ended")) return false
  return (typeof meetingId === "string" && meetingId !== "") || typeof meetingId === "number"
}

async function readState(native) {
  try {
    const state = (await native.state()) || {}
    return { mic: bool(state.mic), camera: bool(state.camera), live: liveCall(state) }
  } catch (_) {
    return { mic: null, camera: null, live: false }
  }
}

// Read the call now, and again on everything that can start, end or change
// it: `mediaChanged`, `callEnded`, the app coming back to the foreground
// (`appStateChanged` active, `visibilitychange` to visible). `onRead(state,
// event)` gets every read (`state.live` says whether there is a call);
// `event` is the `mediaChanged` payload that caused it, if one did. Only
// the latest read is delivered, so a slow one never overwrites a later one.
// Returns a stop function.
export function trackCall(win, doc, onRead) {
  const native = plugin(win)
  if (!native) return () => {}
  let stopped = false
  let seq = 0
  const handles = []
  const check = (event) => {
    const mine = ++seq
    readState(native).then((state) => {
      if (!stopped && mine === seq) onRead(state, event)
    })
  }
  const listen = (name, fn) => {
    if (typeof native.addListener !== "function") return
    try {
      handles.push(native.addListener(name, fn))
    } catch (_) {
      /* a build without this event */
    }
  }
  listen("mediaChanged", (data = {}) => check(data || {}))
  listen("callEnded", () => check())
  listen("appStateChanged", (data = {}) => (data || {}).active !== false && check())
  const onVisible = () => doc.visibilityState !== "hidden" && check()
  const docEvents = !!(doc && typeof doc.addEventListener === "function")
  if (docEvents) doc.addEventListener("visibilitychange", onVisible)
  check()
  const stop = () => {
    stopped = true
    if (docEvents) doc.removeEventListener("visibilitychange", onVisible)
    for (const handle of handles)
      Promise.resolve(handle)
        .then((h) => h && typeof h.remove === "function" && h.remove())
        .catch(() => {})
  }
  // Read the plugin again on demand: a call that came back on its own sends
  // no event (task 01a2bd9f round 2), and the call client's attach says so.
  stop.check = check
  return stop
}

async function readCaps(native) {
  try {
    if (typeof native.capabilities !== "function") throw new Error("none")
    const caps = (await native.capabilities()) || {}
    return { mic: caps.mic === true, camera: caps.camera === true, activeSpeakers: caps.activeSpeakers === true }
  } catch (_) {
    return { mic: false, camera: false, activeSpeakers: false }
  }
}

// Report a LIVE call's state now and on every change; with no live call
// (idle, ended, an older build's unknown) report nothing at all. A
// `mediaChanged` fires when a call ends too (mic false), so it is gated on a
// fresh read like everything else. Returns a stop function.
export function watch(win, doc, push) {
  const native = plugin(win)
  if (!native) return () => {}
  let stopped = false
  let caps = null
  const report = async (state, event) => {
    if (stopped || !state.live || clientMounted(doc)) return
    caps ||= await readCaps(native)
    if (stopped) return
    const mic = event ? bool(event.mic) : state.mic
    const camera = event ? bool(event.camera) : state.camera
    push("meeting_bar_native", { live: true, mic, camera, caps })
  }
  const stopTrack = trackCall(win, doc, report)
  return () => {
    stopped = true
    stopTrack()
  }
}

// Mute or unmute the native call. Pending first; then whatever the call
// CONFIRMS (on a rejection or a timeout, what it reads back), never the ask.
export async function toggleMic(win, doc, push, timeoutMs = MUTE_TIMEOUT_MS) {
  const native = plugin(win)
  if (!native) return "none"
  const before = await readState(native)
  // No live call on this phone (the call is on another device): nothing to
  // ask and nothing to report.
  if (!before.live) return "none"
  const caps = await readCaps(native)
  const { mic: micBefore, camera: cameraBefore } = before
  if (!caps.mic || typeof native.setMuted !== "function" || micBefore === null) {
    push("meeting_bar_native", { live: true, mic: micBefore, camera: cameraBefore, caps })
    return "unsupported"
  }
  push("meeting_bar_native", { live: true, pending: true, mic: micBefore, camera: cameraBefore, caps })
  let timer = null
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error("timeout")), timeoutMs)
  })
  let result = {}
  try {
    result = (await Promise.race([native.setMuted({ muted: before.mic }), timeout])) || {}
  } catch (_) {
    result = {}
  } finally {
    clearTimeout(timer)
  }
  const after = await readState(native)
  // The call ended under the toggle: its mic false is not an "off".
  if (!after.live) return "native"
  const mic = bool(result.mic) ?? after.mic
  if (!clientMounted(doc)) push("meeting_bar_native", { live: true, mic, camera: after.camera, caps })
  return "native"
}

// End the native call. The strip's Leave also runs the server leave
// (`leave_meeting`), so this only has to stop the phone's call.
export function leave(win) {
  const native = plugin(win)
  if (!native || typeof native.leave !== "function") return false
  Promise.resolve()
    .then(() => native.leave())
    .catch(() => {})
  return true
}
