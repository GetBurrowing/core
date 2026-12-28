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
//   * watch: the call's CONFIRMED mic/camera now and on every change
//     (`mediaChanged`: the call screen, Control Centre, AirPods, the host);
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

async function readState(native) {
  try {
    const state = (await native.state()) || {}
    return { mic: bool(state.mic), camera: bool(state.camera) }
  } catch (_) {
    return { mic: null, camera: null }
  }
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

// Report the call's state now and on every change. Returns a stop function.
export function watch(win, doc, push) {
  const native = plugin(win)
  if (!native) return () => {}
  let handle = null
  let stopped = false
  let caps = null
  const report = async (state) => {
    if (stopped || clientMounted(doc)) return
    caps ||= await readCaps(native)
    push("meeting_bar_native", { mic: state.mic, camera: state.camera, caps })
  }
  if (typeof native.addListener === "function") {
    handle = native.addListener("mediaChanged", (data = {}) => report({ mic: bool(data.mic), camera: bool(data.camera) }))
  }
  readState(native).then(report)
  return () => {
    stopped = true
    Promise.resolve(handle)
      .then((h) => h && typeof h.remove === "function" && h.remove())
      .catch(() => {})
  }
}

// Mute or unmute the native call. Pending first; then whatever the call
// CONFIRMS (on a rejection or a timeout, what it reads back), never the ask.
export async function toggleMic(win, doc, push, timeoutMs = MUTE_TIMEOUT_MS) {
  const native = plugin(win)
  if (!native) return "none"
  const caps = await readCaps(native)
  const before = await readState(native)
  if (!caps.mic || typeof native.setMuted !== "function" || before.mic === null) {
    push("meeting_bar_native", { ...before, caps })
    return "unsupported"
  }
  push("meeting_bar_native", { pending: true, ...before, caps })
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
  const mic = bool(result.mic) ?? after.mic
  if (!clientMounted(doc)) push("meeting_bar_native", { mic, camera: after.camera, caps })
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
