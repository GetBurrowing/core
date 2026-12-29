// Coming back to a call this page already holds (task 01a2bd9f stage 1).
// Built into the `meeting_return` island (js/meeting_return_island.js), NOT
// app.js, and fetched by hooks/meeting_client.js through lib/load_island.js
// when the call client mounts.
//
// A page that was reloaded, discarded by the phone while another app was in
// front, or remounted after the server restarted, has lost the server's
// memory that it was in the call, and showed Join while the person was still
// talking. This tells the server, and only in the two cases where the call is
// provably THIS page's (Moore's must 1; opening a page must never take the
// call from another device or another tab):
//
//   * this TAB held the call: a sessionStorage marker (one tab's, never
//     shared) set when the call client's Room connects and cleared when it
//     disconnects, except by the page going away, so a reload keeps it. (A
//     reload's pagehide still disconnects the Room, and LiveKit's report of
//     that usually clears the server's call state first, so a reload
//     usually lands on Join; see MeetingHooks "Coming back to a held call".)
//     Pushed as `call_tab_held {room_name}` on mount and again after a
//     LiveView socket reconnect (stage 3, Moore's item 1: a reconnected page
//     restores only with its own marker, never on the server's rows alone).
//   * this page's own iOS app plugin reports a LIVE call (`liveCall`): pushed
//     as `native_call_live {meeting_id, mic, camera}` on mount, after a
//     reconnect, when the page becomes visible, and when the app comes back
//     to the foreground.
//
// And, only on the meeting page (the status line's host), `call_not_held {}`
// when this page has neither a marker nor a plugin (stage 3, Moore's item 3):
// it can never restore, so the server offers Rejoin at once instead of
// "Checking call status" for the full 15 s.
//
// The server decides whether either restores anything; it never joins a call
// the person does not still hold. Nothing here joins or connects.
//
// Stage 2 adds two reports for the meeting page's call status line
// (PlatformWeb.MeetingLive.CallStatus), both only where that line exists
// (`#meeting-call-status-host`; ChatLive's call client never sees them):
//
//   * `meeting_call_conn {state}`: the browser Room's connected / unknown /
//     lost, from the strip's own watcher (meeting_bar_conn.js `watch`, its
//     15 s connect grace included). Not a second watcher.
//   * a `cause` on the call client's `meeting_left`: "self" when this page
//     or the presence layer was leaving on purpose, "replaced" for
//     DUPLICATE_IDENTITY, "remote" otherwise, so the server can tell a
//     CONFIRMED drop from a Leave. In the iOS app the plugin's ended phase
//     decides (`ended(local)` is the person's own hang-up); a phase that says
//     nothing leaves the cause off, which the server reads as "not confirmed".
import { liveCall, plugin } from "./meeting_bar_native.js"
import { watch as watchConn } from "./meeting_bar_conn.js"

export const MARKER_KEY = "burrow:call-tab"
export const TAB_EVENT = "call_tab_held"
export const NATIVE_EVENT = "native_call_live"
export const NOT_HELD_EVENT = "call_not_held"
export const CONN_EVENT = "meeting_call_conn"
export const STATUS_HOST_ID = "meeting-call-status-host"

const bool = (v) => (typeof v === "boolean" ? v : null)

function session(win) {
  try {
    return (win && win.sessionStorage) || null
  } catch (_) {
    return null
  }
}

export function readMarker(win) {
  const store = session(win)
  if (!store) return null
  try {
    const value = store.getItem(MARKER_KEY)
    return typeof value === "string" && value !== "" ? value : null
  } catch (_) {
    return null
  }
}

export function setMarker(win, roomName) {
  const store = session(win)
  if (!store || typeof roomName !== "string" || roomName === "") return
  try {
    store.setItem(MARKER_KEY, roomName)
  } catch (_) {
    /* storage full or blocked: no marker, so no restore, which is safe */
  }
}

export function clearMarker(win) {
  const store = session(win)
  if (!store) return
  try {
    store.removeItem(MARKER_KEY)
  } catch (_) {
    /* nothing to clear */
  }
}

// The iOS app's video-only companion connection (`video:user:<uuid>`, task
// 01a13ca2) is not the call: the phone's native call is.
function callRoomName(room) {
  if (!room || typeof room.name !== "string" || room.name === "") return null
  const identity = room.localParticipant && room.localParticipant.identity
  if (typeof identity === "string" && identity.startsWith("video:")) return null
  return room.name
}

// The marker's writer. Installed once per window: it outlives every call
// client element, so a leave on a page with no client mounted still clears.
// A page exit (pagehide, or a beforeunload nobody cancelled) tears the Room
// down too (meeting_client.js `_onPageHide`); that disconnect must KEEP the
// marker, or a reload back before LiveKit reports that leave could never
// restore. `pageshow` from the back-forward
// cache is the same page living on.
export function watchMarker(win) {
  if (!win || typeof win.addEventListener !== "function" || win.__burrow_call_tab_watch) return
  win.__burrow_call_tab_watch = true
  let exiting = false
  win.addEventListener("livekit:room-connected", (event) => {
    exiting = false
    const name = callRoomName(event && event.detail && event.detail.room)
    if (name) setMarker(win, name)
  })
  win.addEventListener("livekit:room-disconnected", () => {
    if (!exiting) clearMarker(win)
  })
  win.addEventListener("pagehide", () => {
    exiting = true
  })
  win.addEventListener("beforeunload", (event) => {
    if (!(event && event.defaultPrevented)) exiting = true
  })
  win.addEventListener("pageshow", () => {
    exiting = false
  })
}

// The hook pushes go to: the latest mounted call client. A destroyed one's
// element has left the document.
const alive = (hook) =>
  !!hook && typeof hook.pushEvent === "function" && (!hook.el || hook.el.isConnected !== false)

// One set of plugin and document listeners per window, each sending to
// whichever call client is current, so remounts never stack listeners.
function watchPlugin(win, doc, state) {
  const native = plugin(win)
  if (!native || state.pluginWatched) return native
  state.pluginWatched = true
  if (typeof native.addListener === "function") {
    try {
      native.addListener("appStateChanged", (data) => {
        if (!data || data.active !== false) state.check()
      })
    } catch (_) {
      /* a build without this event */
    }
  }
  if (doc && typeof doc.addEventListener === "function") {
    doc.addEventListener("visibilitychange", () => {
      if (doc.visibilityState !== "hidden") state.check()
    })
  }
  return native
}

// The presence layer's explicit leave (the strip, the phone sheet, the lock
// screen, a host's end), as meeting_bar_conn.js reads it.
function presenceLeaving(win) {
  try {
    const p = win && win.__meetingPresence
    return !!(p && typeof p.state === "function" && p.state().explicitLeave)
  } catch (_) {
    return false
  }
}

// The cause the iOS app's plugin gives for an ended call, from its
// `phase` (`String(describing: CallState.phase)`: "ended(local)", ...).
export function nativeCause(state) {
  const phase = state && typeof state.phase === "string" ? state.phase : ""
  if (!phase.startsWith("ended")) return null
  if (phase === "ended(local)") return "self"
  if (phase === "ended(replaced)") return "replaced"
  return phase.startsWith("ended(") ? "remote" : null
}

// Why a web call's `meeting_left` happened: this page leaving (`_leaving`,
// set by every deliberate leave in meeting_client.js), the presence
// layer's leave, the same person's other connection, or none of those.
export function webCause(hook, win, payload) {
  if (payload && payload.reason === "duplicate_identity") return "replaced"
  if ((hook && hook._leaving) || presenceLeaving(win)) return "self"
  return "remote"
}

// The web call Room this page holds, for `meeting_left`'s `room_name`
// (Moore's must (a), task 01a2bd9f): the server compares it with the
// person's own call and closes nothing else, so a tab that adopted call 1's
// Room after a move-over cannot close call 2 with its late leave. Read when
// a client attaches (an ADOPTED Room fires no connect event) and on every
// connect; the call client clears `__livekit_room` before it pushes
// `meeting_left`, so a disconnect keeps the name for exactly that one leave.
function roomState(win) {
  return (win.__burrow_left_room ||= { room: null, last: null, watched: false })
}

export function watchRoom(win) {
  const rs = roomState(win)
  const now = callRoomName(win.__livekit_room || win.__livekitRoom)
  if (now) rs.room = now
  if (rs.watched || typeof win.addEventListener !== "function") return rs
  rs.watched = true
  win.addEventListener("livekit:room-connected", (event) => {
    const name = callRoomName(event && event.detail && event.detail.room)
    if (name) rs.room = name
  })
  win.addEventListener("livekit:room-disconnected", () => {
    if (rs.room) rs.last = rs.room
    rs.room = null
  })
  return rs
}

// The room a `meeting_left` being pushed now is about, or null.
export function leftRoom(win) {
  const rs = roomState(win)
  const name = rs.room || rs.last
  rs.last = null
  return name
}

// Wrap the call client's pushEvent once, so its `meeting_left` carries a
// cause and, for a web Room, its `room_name`. A native call (one this client
// reported attached) waits for the plugin's phase and sends no room name;
// anything that goes wrong sends it without a cause.
export function annotateLeaves(hook, win) {
  if (!hook || typeof hook.pushEvent !== "function" || hook.__burrow_left_cause) return
  hook.__burrow_left_cause = true
  const push = hook.pushEvent.bind(hook)
  let native = false
  hook.pushEvent = (event, payload, ...rest) => {
    if (event === "native_call_attached") {
      native = true
      // The status line's watcher reads the plugin again: a call that came
      // back on its own (an already_in_call join) sent no event, and a stale
      // read from the drop would say "Checking call status" for good.
      const conn = win.__burrow_meeting_return_state && win.__burrow_meeting_return_state.stopConn
      if (conn && typeof conn.recheck === "function") conn.recheck()
    }
    if (event !== "meeting_left") return push(event, payload, ...rest)
    const base = payload && typeof payload === "object" ? payload : {}
    const wasNative = native
    native = false
    if (!wasNative || hook._leaving) {
      const room = wasNative ? null : leftRoom(win)
      const extra = room ? { cause: webCause(hook, win, base), room_name: room } : { cause: webCause(hook, win, base) }
      return push(event, { ...base, ...extra }, ...rest)
    }
    const p = plugin(win)
    if (!p || typeof p.state !== "function") return push(event, base, ...rest)
    return Promise.resolve()
      .then(() => p.state())
      .then(
        (s) => nativeCause(s),
        () => null,
      )
      .then((cause) => push(event, cause ? { ...base, cause } : base, ...rest))
  }
}

const statusHost = (doc) => !!(doc && typeof doc.getElementById === "function" && doc.getElementById(STATUS_HOST_ID))

// The status line's connection watcher, only on a page that has the line
// (one per window, reporting to whichever call client is current).
function watchStatus(hook, win, doc, state) {
  if (state.stopConn) {
    state.stopConn()
    state.stopConn = null
  }
  if (!statusHost(doc)) return
  try {
    state.stopConn = watchConn(win, doc, (_event, payload) => {
      if (alive(state.hook)) state.hook.pushEvent(CONN_EVENT, payload)
    })
  } catch (_) {
    state.stopConn = null
  }
}

// Attach a mounted call client (`hook`: pushEvent, el). Returns the read
// it started (a promise), for tests.
export function attach(hook, win = typeof window !== "undefined" ? window : null, doc = typeof document !== "undefined" ? document : null) {
  if (!win) return Promise.resolve()
  watchMarker(win)
  const state = (win.__burrow_meeting_return_state ||= { hook: null, seq: 0, pluginWatched: false })
  state.hook = hook
  watchRoom(win)
  annotateLeaves(hook, win)
  watchStatus(hook, win, doc, state)

  state.check = () => {
    const native = plugin(win)
    if (!native || typeof native.state !== "function") return Promise.resolve()
    const mine = ++state.seq
    return Promise.resolve()
      .then(() => native.state())
      .then((s) => {
        if (mine !== state.seq || !liveCall(s) || !alive(state.hook)) return
        state.hook.pushEvent(NATIVE_EVENT, {
          meeting_id: String(s.meetingId),
          mic: bool(s.mic),
          camera: bool(s.camera),
        })
      })
      .catch(() => {})
  }

  watchPlugin(win, doc, state)
  watchReconnect(hook, () => report(hook, win, doc, state))
  return report(hook, win, doc, state)
}

// What this page holds, said on mount and after every socket reconnect.
//
// The marker goes with whether this page still has its own call Room
// (`has_room`). A page without one (a reload, which usually lands on Join)
// that the server refuses (`held: false`) clears its marker and says
// `call_not_held`: left behind, the marker would take the call the person
// later joins on another computer, at this tab's next reload or reconnect
// (task 01a2bd9f, Moore's round 2 must 2). A page that still has its Room
// keeps it; the server keeps that report for a restore.
function report(hook, win, doc, state) {
  const marker = readMarker(win)
  if (marker && alive(hook)) {
    const room = win.__livekit_room || win.__livekitRoom
    const hasRoom = !!callRoomName(room)
    // The Room's own mic and camera, so a restore with no committed state (a
    // server restart wiped it) enters as the call IS, never "Mic off" over a
    // live mic (7004 step 5).
    const lp = hasRoom ? room.localParticipant || {} : null
    const media = lp ? { mic: bool(lp.isMicrophoneEnabled), camera: bool(lp.isCameraEnabled) } : {}
    hook.pushEvent(TAB_EVENT, { room_name: marker, has_room: hasRoom, ...media }, (reply) => {
      if (hasRoom || !reply || reply.held !== false) return
      clearMarker(win)
      if (!plugin(win) && statusHost(doc) && alive(hook)) hook.pushEvent(NOT_HELD_EVENT, {})
    })
  } else if (!plugin(win) && statusHost(doc) && alive(hook)) hook.pushEvent(NOT_HELD_EVENT, {})
  return state.check()
}

// LiveView calls `reconnected` on the hook instance once its socket has
// rejoined (the new server process is mounted). Wrapped once per hook.
function watchReconnect(hook, again) {
  if (!hook || hook.__burrow_reconnect) return
  hook.__burrow_reconnect = true
  const own = hook.reconnected
  hook.reconnected = function (...args) {
    if (typeof own === "function") own.apply(this, args)
    return again()
  }
}
