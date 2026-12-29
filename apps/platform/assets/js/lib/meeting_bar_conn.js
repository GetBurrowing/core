// Whether the call the in-call strip names is still REACHABLE from this page
// (task 01a2ba9f stage 3). Built into the `meeting_bar_conn` island
// (js/meeting_bar_conn_island.js), NOT app.js, and fetched by
// hooks/meeting_bar.js through lib/load_island.js when the strip mounts.
//
// The server's MeetingState row outlives the media. After a full page load
// (a browser back across one, a reload) the LiveKit Room is gone, but the row
// still says "in call", so the strip used to read "In call · Mic on" and
// offer "Return to call" for a call nobody could return to. This watcher
// tells the strip what the page can actually see, as `meeting_bar_conn`:
//
//   * `connected` — a connected web Room, or the iOS app's LIVE native call
//     (CallKit owns the media there, and there is never a web Room: a null
//     `window.__livekit_room` is normal, not missing). The plugin alone is
//     not a call: the strip shows in the app for a call on another device,
//     and an app killed mid-call reopens with no call (Moore's review), so
//     the plugin's `state()` must show one (`liveCall`);
//   * `unknown` — no Room at all once a normal connect would have finished:
//     "Call status unavailable", with View call and Leave;
//   * `lost` — a Room this page had, gone or dead, and no call client
//     already retrying it: "Disconnected", with Reconnect (when online) and
//     Leave.
//
// A Room still connecting or reconnecting is undecided: the reconnect
// contract in meeting_presence.js shows that, and nothing is reported.

import { plugin, trackCall } from "./meeting_bar_native.js"

// How long a page may take to connect its Room before "Call status
// unavailable" may show: livekit-client's own connect timeout
// (`roomConnectOptionDefaults`: websocketTimeout and peerConnectionTimeout,
// both 15 s). Anything sooner can still be a normal join, and the
// unavailable state must never flash on one.
export const CONNECT_GRACE_MS = 15000

// After a Room disconnects, how long to wait before calling it lost. A
// deliberate Leave and a host's end both disconnect the Room a moment before
// the server takes the strip away, so the strip must not read "Disconnected"
// in between. One LiveView round trip; the strip's removal cancels it.
export const SETTLE_MS = 1500

// The iOS app's native call owns the media: the same check as the strip's
// own `nativeCallOwnsMedia` (hooks/meeting_bar.js), through the plugin
// lookup the native island uses.
export function nativeCall(win) {
  try {
    return !!(win && win.Capacitor && win.Capacitor.isNativePlatform && win.Capacitor.isNativePlatform() && plugin(win))
  } catch (_) {
    return false
  }
}

const pinnedRoom = (win) => (win && (win.__livekit_room || win.__livekitRoom)) || null

// MeetingClient is retrying a dropped Room itself (its rejoin loop). Its own
// Reconnecting… / Connection lost go through meeting_presence.js; the strip
// stands back.
function clientRecovering(doc) {
  try {
    const owner = doc && doc.getElementById && doc.getElementById("meeting-connection-banner")
    return !!(owner && owner._owner && owner._owner._connLost)
  } catch (_) {
    return false
  }
}

const offline = (win) => !!(win && win.navigator && win.navigator.onLine === false)

// What the strip should say, or null for "undecided, say nothing".
// `dropped`: this page saw its Room disconnect, so a missing Room is a loss,
// not an unknown.
// `native`: whether the native call owns the media, as the strip decides it
// (its `nativeCallOwnsMedia`, which also sees the page's registered web
// Room); this module's own `nativeCall` when not given.
export function classify(win, doc, { dropped = false, native = nativeCall(win) } = {}) {
  if (native) return { state: "connected" }
  const room = pinnedRoom(win)
  const state = room && room.state
  if (state === "connected") return { state: "connected" }
  if (clientRecovering(doc)) return null
  if (!room || state === "disconnected") {
    if (dropped || room) return { state: "lost", reconnect: !offline(win) }
    return { state: "unknown" }
  }
  return null
}

// This tab cannot be holding the call (task 01a2bd9f stage 4, Moore's
// ruling on F2): the strip is mounted (`#meeting-top-bar`), it says this
// tab's LiveView is not in the call or joining it (`data-tab-call`, the
// server's `in_meeting`), and the tab has no call marker (meeting_return.js
// `burrow:call-tab`). The same knowledge as the meeting page's
// `call_not_held`: no Room is coming, so the connect grace is not owed. A
// storage that cannot be read counts as a marker (the grace, as before).
// On the meeting page's status line the strip is not mounted, so never.
export function heldNowhereHere(win, doc) {
  const strip = doc?.getElementById?.("meeting-top-bar")
  if (!strip || strip.getAttribute("data-tab-call") !== "false") return false
  try {
    return !win.sessionStorage.getItem("burrow:call-tab")
  } catch (_) {
    return false
  }
}

// A deliberate leave the page already noted (the strip's Leave, the guard,
// the phone sheet, a host's end): a disconnect after it is not a loss.
function leftOnPurpose(win) {
  try {
    const p = win && win.__meetingPresence
    return !!(p && p.state && p.state().explicitLeave)
  } catch (_) {
    return false
  }
}

// Watch from the strip's mount. `push(event, payload)` goes to the strip's
// LiveComponent. Returns a stop function (the strip's `destroyed`).
// `native()`: the strip's own native-call check (hooks/meeting_bar.js
// `nativeCallOwnsMedia`). Inside the app a channel call is a web Room, and
// only the strip can see that Room in the page's registry (task 01a2ba9f
// stage 4 review).
//
// The native call counts only while the plugin's `state()` shows it live:
// read at once (undecided until then), and again on every call change and
// return to the foreground (`trackCall`). No live call is no Room: unknown
// after the grace, as on any page.
export function watch(win, doc, push, { grace = CONNECT_GRACE_MS, settle = SETTLE_MS, native: owns = () => nativeCall(win) } = {}) {
  // The server renders `connected` until told otherwise.
  let last = "connected"
  let lastReconnect = null
  let timer = null
  let stopped = false
  let dropped = false
  let live = false
  const native = () => live && owns()

  const report = (next) => {
    if (stopped || !next) return
    const reconnect = next.state === "lost" ? next.reconnect : null
    if (next.state === last && reconnect === lastReconnect) return
    last = next.state
    lastReconnect = reconnect
    push("meeting_bar_conn", next.state === "lost" ? { state: "lost", reconnect } : { state: next.state })
  }

  const later = (ms) => {
    clearTimeout(timer)
    timer = setTimeout(() => {
      timer = null
      if (!leftOnPurpose(win)) report(classify(win, doc, { dropped, native: native() }))
    }, ms)
  }

  const onConnected = () => {
    dropped = false
    clearTimeout(timer)
    timer = null
    report({ state: "connected" })
  }
  const onDropped = () => {
    if (native()) return
    dropped = true
    // A Room still pinned but dead dropped by itself: every deliberate leave
    // (the strip's, the call client's, a host's end) unpins it first. Say so
    // at once, so the strip never reads "Microphone on" over a dead call.
    const room = pinnedRoom(win)
    if (room && room.state === "disconnected" && !leftOnPurpose(win)) {
      clearTimeout(timer)
      timer = null
      report(classify(win, doc, { dropped, native: native() }))
    } else later(settle)
  }
  const onState = (e) => {
    const s = e && e.detail && e.detail.state
    if (s === "connected" || s === "reconnected") onConnected()
    else if (s === "disconnected" || s === "lost") onDropped()
  }
  const onNetwork = () => {
    if (last === "lost") report(classify(win, doc, { dropped: true, native: native() }))
  }

  win.addEventListener("livekit:room-connected", onConnected)
  win.addEventListener("livekit:room-disconnected", onDropped)
  win.addEventListener("online", onNetwork)
  win.addEventListener("offline", onNetwork)
  if (doc && doc.addEventListener) doc.addEventListener("livekit:state", onState)

  // No marker, not joining, and no live native call: unknown at once. With
  // the plugin, "no live call" is known only after its first read.
  const quick = heldNowhereHere(win, doc)
  let firstRead = !!plugin(win)
  const now = classify(win, doc, { native: native() })
  if (now && now.state === "connected") report(now)
  else later(quick && !firstRead ? 0 : grace)

  const stopCall = trackCall(win, doc, (state) => {
    const was = native()
    live = state.live
    if (stopped) return
    const first = firstRead
    firstRead = false
    if (native()) onConnected()
    else if (first && quick) later(0)
    // A native call that ended (or a killed app's that is gone): the call is
    // over, so the grace is not owed again; say what the page sees once the
    // server has had its round trip to take the strip away.
    else if (was) later(settle)
  })

  const stop = () => {
    stopped = true
    stopCall()
    clearTimeout(timer)
    win.removeEventListener("livekit:room-connected", onConnected)
    win.removeEventListener("livekit:room-disconnected", onDropped)
    win.removeEventListener("online", onNetwork)
    win.removeEventListener("offline", onNetwork)
    if (doc && doc.removeEventListener) doc.removeEventListener("livekit:state", onState)
  }
  // The native call's state read again (meeting_return.js, on the call
  // client's native_call_attached): an already_in_call join after the call
  // came back on its own sends no plugin event (task 01a2bd9f round 2).
  stop.recheck = () => stopCall.check?.()
  return stop
}
