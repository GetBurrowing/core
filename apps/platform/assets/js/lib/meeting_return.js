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
//     disconnects, except by the page going away, so a reload keeps it.
//     Pushed as `call_tab_held {room_name}` once per mount.
//   * this page's own iOS app plugin reports a LIVE call (`liveCall`): pushed
//     as `native_call_live {meeting_id, mic, camera}` on mount, when the page
//     becomes visible, and when the app comes back to the foreground.
//
// The server decides whether either restores anything; it never joins a call
// the person does not still hold. Nothing here joins or connects.
import { liveCall, plugin } from "./meeting_bar_native.js"

export const MARKER_KEY = "burrow:call-tab"
export const TAB_EVENT = "call_tab_held"
export const NATIVE_EVENT = "native_call_live"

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
// marker, or a reload could never restore. `pageshow` from the back-forward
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

// Attach a mounted call client (`hook`: pushEvent, el). Returns the read
// it started (a promise), for tests.
export function attach(hook, win = typeof window !== "undefined" ? window : null, doc = typeof document !== "undefined" ? document : null) {
  if (!win) return Promise.resolve()
  watchMarker(win)
  const state = (win.__burrow_meeting_return_state ||= { hook: null, seq: 0, pluginWatched: false })
  state.hook = hook

  const marker = readMarker(win)
  if (marker && alive(hook)) hook.pushEvent(TAB_EVENT, { room_name: marker })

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
  return state.check()
}
