import { describe, it, expect, vi, beforeEach, afterEach } from "vitest"
import {
  annotateLeaves,
  leftRoom,
  watchRoom,
  attach,
  CONN_EVENT,
  nativeCause,
  STATUS_HOST_ID,
  webCause,
  MARKER_KEY,
  NATIVE_EVENT,
  NOT_HELD_EVENT,
  TAB_EVENT,
  readMarker,
  watchMarker,
} from "../js/lib/meeting_return.js"
import * as island from "../js/meeting_return_island.js"

// Task 01a2bd9f stage 1: a page that comes back to a call it already holds
// tells the server, and only when the call is provably this page's.

function fakeStorage() {
  const data = new Map()
  return {
    getItem: (k) => (data.has(k) ? data.get(k) : null),
    setItem: (k, v) => data.set(k, String(v)),
    removeItem: (k) => data.delete(k),
    data,
  }
}

function fakeTarget() {
  const listeners = {}
  return {
    listeners,
    addEventListener: (name, fn) => (listeners[name] ||= []).push(fn),
    removeEventListener: (name, fn) => {
      listeners[name] = (listeners[name] || []).filter((f) => f !== fn)
    },
    fire(name, event = {}) {
      for (const fn of listeners[name] || []) fn(event)
    },
  }
}

function fakeWin({ plugin = null } = {}) {
  const win = fakeTarget()
  win.sessionStorage = fakeStorage()
  if (plugin) win.Capacitor = { Plugins: { BurrowMeetings: plugin } }
  return win
}

function fakeDoc() {
  const doc = fakeTarget()
  doc.visibilityState = "visible"
  return doc
}

function fakePlugin(initial = { phase: "connected", meetingId: "m-1", mic: false, camera: false }) {
  const listeners = {}
  const plugin = {
    current: initial,
    state: vi.fn(async () => plugin.current),
    addListener: vi.fn((name, fn) => {
      ;(listeners[name] ||= []).push(fn)
      return { remove: () => {} }
    }),
    emit(name, data) {
      for (const fn of listeners[name] || []) fn(data)
    },
  }
  return plugin
}

// `push` is the spy; `pushEvent` is wrapped by the island on attach.
function fakeHook() {
  const push = vi.fn()
  return { el: { isConnected: true }, pushEvent: push, push }
}

const room = (name, identity = "user:u-1") => ({ name, localParticipant: { identity } })

const flush = () => new Promise((r) => setTimeout(r, 0))

describe("the island", () => {
  it("publishes attach on its global", () => {
    expect(island.attach).toBe(attach)
    expect(globalThis.window?.__burrow_meeting_return?.attach ?? attach).toBe(attach)
  })
})

describe("native_call_live: the page's own plugin", () => {
  it("pushes on mount only when the plugin reports a LIVE call, with its meetingId and media", async () => {
    const plugin = fakePlugin({ phase: "connected", meetingId: "m-42", mic: false, camera: true })
    const hook = fakeHook()
    await attach(hook, fakeWin({ plugin }), fakeDoc())

    expect(hook.push).toHaveBeenCalledWith(NATIVE_EVENT, {
      meeting_id: "m-42",
      mic: false,
      camera: true,
    })
  })

  for (const [label, s] of [
    ["idle", { phase: "idle", meetingId: "m-1", mic: false }],
    ["ended", { phase: "ended_remote", meetingId: "m-1" }],
    ["no phase (an older build)", { meetingId: "m-1", mic: true }],
    ["no meetingId", { phase: "connected" }],
  ]) {
    it(`pushes nothing when the plugin's call is ${label}`, async () => {
      const hook = fakeHook()
      await attach(hook, fakeWin({ plugin: fakePlugin(s) }), fakeDoc())
      expect(hook.push).not.toHaveBeenCalled()
    })
  }

  it("re-reads when the page becomes visible and when the app comes back to the foreground", async () => {
    const plugin = fakePlugin({ phase: "idle" })
    const win = fakeWin({ plugin })
    const doc = fakeDoc()
    const hook = fakeHook()
    await attach(hook, win, doc)
    expect(plugin.state).toHaveBeenCalledTimes(1)
    expect(hook.push).not.toHaveBeenCalled()

    plugin.current = { phase: "connected", meetingId: "m-7", mic: true, camera: false }
    doc.visibilityState = "visible"
    doc.fire("visibilitychange")
    await flush()
    expect(plugin.state).toHaveBeenCalledTimes(2)
    expect(hook.push).toHaveBeenLastCalledWith(NATIVE_EVENT, {
      meeting_id: "m-7",
      mic: true,
      camera: false,
    })

    plugin.emit("appStateChanged", { active: true })
    await flush()
    expect(plugin.state).toHaveBeenCalledTimes(3)
    expect(hook.push).toHaveBeenCalledTimes(2)

    // Going to the background reads nothing.
    plugin.emit("appStateChanged", { active: false })
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
    await flush()
    expect(plugin.state).toHaveBeenCalledTimes(3)
  })

  it("a remount sends to the new call client and does not stack listeners", async () => {
    const plugin = fakePlugin({ phase: "connected", meetingId: "m-1", mic: false })
    const win = fakeWin({ plugin })
    const doc = fakeDoc()
    const first = fakeHook()
    await attach(first, win, doc)
    first.el.isConnected = false
    const second = fakeHook()
    await attach(second, win, doc)

    doc.fire("visibilitychange")
    await flush()
    expect(first.push).toHaveBeenCalledTimes(1)
    expect(second.push).toHaveBeenCalledTimes(2)
    expect(plugin.addListener).toHaveBeenCalledTimes(1)
  })

  it("with no plugin nothing is read or pushed", async () => {
    const hook = fakeHook()
    const doc = fakeDoc()
    await attach(hook, fakeWin(), doc)
    doc.fire("visibilitychange")
    await flush()
    expect(hook.push).not.toHaveBeenCalled()
    expect(doc.listeners.visibilitychange).toBeUndefined()
  })
})

describe("call_tab_held: the sessionStorage marker", () => {
  let win
  beforeEach(() => {
    win = fakeWin()
    watchMarker(win)
  })

  it("is set when the call's Room connects and cleared when it disconnects", () => {
    expect(readMarker(win)).toBe(null)
    win.fire("livekit:room-connected", { detail: { room: room("space-abc") } })
    expect(win.sessionStorage.data.get(MARKER_KEY)).toBe("space-abc")

    win.fire("livekit:room-disconnected")
    expect(readMarker(win)).toBe(null)
  })

  it("survives the page going away, so a reload of this tab still has it", () => {
    win.fire("livekit:room-connected", { detail: { room: room("space-abc") } })
    win.fire("pagehide")
    win.fire("livekit:room-disconnected")
    expect(readMarker(win)).toBe("space-abc")
  })

  it("a beforeunload someone cancelled (the person chose Stay) is not a page exit", () => {
    win.fire("livekit:room-connected", { detail: { room: room("space-abc") } })
    win.fire("beforeunload", { defaultPrevented: true })
    win.fire("livekit:room-disconnected")
    expect(readMarker(win)).toBe(null)
  })

  it("the app's video-only companion connection is not the call", () => {
    win.fire("livekit:room-connected", { detail: { room: room("space-abc", "video:user:u-1") } })
    expect(readMarker(win)).toBe(null)
  })

  it("is installed once per window", () => {
    watchMarker(win)
    expect(win.listeners["livekit:room-connected"]).toHaveLength(1)
  })

  it("on mount, a tab holding the marker pushes call_tab_held with the room name", async () => {
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = fakeHook()
    await attach(hook, win, fakeDoc())
    expect(hook.push).toHaveBeenCalledWith(TAB_EVENT, { room_name: "space-abc", has_room: false }, expect.any(Function))
  })

  it("a tab without the marker pushes nothing", async () => {
    const hook = fakeHook()
    await attach(hook, win, fakeDoc())
    expect(hook.push).not.toHaveBeenCalled()
  })

  it("a window without sessionStorage pushes nothing and does not throw", async () => {
    const bare = fakeTarget()
    const hook = fakeHook()
    await attach(hook, bare, fakeDoc())
    bare.fire("livekit:room-connected", { detail: { room: room("space-abc") } })
    expect(hook.push).not.toHaveBeenCalled()
  })
})

// ── Stage 2: the meeting page's call status line ───────────────────────

// A meeting page: the status line's host is in the document.
function statusDoc() {
  const doc = fakeDoc()
  doc.getElementById = (id) => (id === STATUS_HOST_ID ? { id } : null)
  return doc
}

function spyHook() {
  const calls = []
  const hook = {
    el: { isConnected: true },
    calls,
    pushEvent(event, payload) {
      calls.push([event, payload])
    },
  }
  return hook
}

describe("the leave cause on meeting_left (confirmed drop vs Leave)", () => {
  it("a web Room that ended with nobody leaving is remote", () => {
    const hook = spyHook()
    annotateLeaves(hook, fakeWin())
    hook.pushEvent("meeting_left", {})
    expect(hook.calls).toEqual([["meeting_left", { cause: "remote" }]])
  })

  it("this page leaving on purpose (_leaving) is self", () => {
    const hook = spyHook()
    annotateLeaves(hook, fakeWin())
    hook._leaving = true
    hook.pushEvent("meeting_left", {})
    expect(hook.calls).toEqual([["meeting_left", { cause: "self" }]])
  })

  it("the presence layer's explicit leave is self", () => {
    const win = fakeWin()
    win.__meetingPresence = { state: () => ({ explicitLeave: true }) }
    const hook = spyHook()
    annotateLeaves(hook, win)
    hook.pushEvent("meeting_left", {})
    expect(hook.calls).toEqual([["meeting_left", { cause: "self" }]])
  })

  it("DUPLICATE_IDENTITY is replaced, and keeps its reason", () => {
    expect(webCause({}, fakeWin(), { reason: "duplicate_identity" })).toBe("replaced")
    const hook = spyHook()
    annotateLeaves(hook, fakeWin())
    hook.pushEvent("meeting_left", { reason: "duplicate_identity" })
    expect(hook.calls).toEqual([["meeting_left", { reason: "duplicate_identity", cause: "replaced" }]])
  })

  it("other events pass through untouched, and the wrap happens once", () => {
    const hook = spyHook()
    annotateLeaves(hook, fakeWin())
    const wrapped = hook.pushEvent
    annotateLeaves(hook, fakeWin())
    expect(hook.pushEvent).toBe(wrapped)
    hook.pushEvent("media_states", { a: 1 })
    expect(hook.calls).toEqual([["media_states", { a: 1 }]])
  })

  for (const [phase, cause] of [
    ["ended(local)", "self"],
    ["ended(replaced)", "replaced"],
    ["ended(remoteEnded)", "remote"],
    ["ended(removed)", "remote"],
    ["ended(failed)", "remote"],
    ["connected", null],
    ["idle", null],
    [undefined, null],
  ]) {
    it(`a native call whose plugin phase is ${phase} gives cause ${cause}`, async () => {
      expect(nativeCause({ phase })).toBe(cause)
      const plugin = fakePlugin({ phase, meetingId: "m-1" })
      const hook = spyHook()
      annotateLeaves(hook, fakeWin({ plugin }))
      hook.pushEvent("native_call_attached", { capabilities: {} })
      await hook.pushEvent("meeting_left", {})
      const left = hook.calls.find(([e]) => e === "meeting_left")
      expect(left).toEqual(["meeting_left", cause ? { cause } : {}])
    })
  }

  it("a native call whose plugin cannot answer sends no cause (not confirmed)", async () => {
    const plugin = fakePlugin()
    plugin.state = vi.fn(async () => {
      throw new Error("gone")
    })
    const hook = spyHook()
    annotateLeaves(hook, fakeWin({ plugin }))
    hook.pushEvent("native_call_attached", {})
    await hook.pushEvent("meeting_left", {})
    expect(hook.calls.at(-1)).toEqual(["meeting_left", {}])
  })

  it("is on every page (chat too), not only where the status line is", async () => {
    const elsewhere = spyHook()
    await attach(elsewhere, fakeWin(), fakeDoc())
    elsewhere.pushEvent("meeting_left", {})
    expect(elsewhere.calls.at(-1)).toEqual(["meeting_left", { cause: "remote" }])

    const onPage = spyHook()
    await attach(onPage, fakeWin(), statusDoc())
    onPage.pushEvent("meeting_left", {})
    expect(onPage.calls.at(-1)).toEqual(["meeting_left", { cause: "remote" }])
  })
})

describe("meeting_call_conn: the strip's watcher, reused", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  it("a page with no Room says unknown only after the 15 s connect grace", async () => {
    const hook = spyHook()
    const win = fakeWin()
    await attach(hook, win, statusDoc())
    vi.advanceTimersByTime(14_999)
    expect(hook.calls.filter(([e]) => e === CONN_EVENT)).toEqual([])
    vi.advanceTimersByTime(1)
    expect(hook.calls.filter(([e]) => e === CONN_EVENT)).toEqual([[CONN_EVENT, { state: "unknown" }]])
  })

  it("a Room that connects reports connected", async () => {
    const hook = spyHook()
    const win = fakeWin()
    await attach(hook, win, statusDoc())
    vi.advanceTimersByTime(15_000)
    win.fire("livekit:room-connected", { detail: { room: room("space-abc") } })
    expect(hook.calls.filter(([e]) => e === CONN_EVENT).at(-1)).toEqual([CONN_EVENT, { state: "connected" }])
  })

  it("a page without the status line starts no watcher", async () => {
    const hook = spyHook()
    await attach(hook, fakeWin(), fakeDoc())
    vi.advanceTimersByTime(20_000)
    expect(hook.calls.filter(([e]) => e === CONN_EVENT)).toEqual([])
  })
})

describe("meeting_left names its room (Moore's must (a))", () => {
  it("a connected web Room: the leave carries its room name", () => {
    const win = fakeWin()
    const hook = spyHook()
    watchRoom(win)
    annotateLeaves(hook, win)
    win.fire("livekit:room-connected", { detail: { room: room("space-room-1") } })
    // The call client clears its Room (firing room-disconnected) BEFORE it
    // pushes meeting_left.
    win.fire("livekit:room-disconnected")
    hook.pushEvent("meeting_left", {})
    expect(hook.calls.at(-1)).toEqual(["meeting_left", { cause: "remote", room_name: "space-room-1" }])
  })

  it("an ADOPTED Room (no connect event) is read on attach", async () => {
    const win = fakeWin()
    win.__livekit_room = room("space-room-1")
    const hook = spyHook()
    await attach(hook, win, fakeDoc())
    win.__livekit_room = null
    win.fire("livekit:room-disconnected")
    hook.pushEvent("meeting_left", {})
    expect(hook.calls.at(-1)[1].room_name).toBe("space-room-1")
  })

  it("the name is used for one leave only, so a later failed join never names an old room", () => {
    const win = fakeWin()
    watchRoom(win)
    win.fire("livekit:room-connected", { detail: { room: room("space-room-1") } })
    win.fire("livekit:room-disconnected")
    expect(leftRoom(win)).toBe("space-room-1")
    expect(leftRoom(win)).toBe(null)
  })

  it("the companion video Room is not the call", () => {
    const win = fakeWin()
    watchRoom(win)
    win.fire("livekit:room-connected", { detail: { room: room("space-room-1", "video:user:u-1") } })
    expect(leftRoom(win)).toBe(null)
  })

  it("a native call's leave carries no room name", async () => {
    const plugin = fakePlugin({ phase: "ended(remoteEnded)", meetingId: "m-1" })
    const win = fakeWin({ plugin })
    watchRoom(win)
    win.fire("livekit:room-connected", { detail: { room: room("space-room-1") } })
    const hook = spyHook()
    annotateLeaves(hook, win)
    hook.pushEvent("native_call_attached", {})
    await hook.pushEvent("meeting_left", {})
    expect(hook.calls.at(-1)).toEqual(["meeting_left", { cause: "remote" }])
  })
})

// ── Stage 3 (Moore's items 1 and 3) ────────────────────────────────────

// A call client hook as LiveView builds one: its own `reconnected`, which
// LiveView calls on the instance after the socket rejoins.
function reconnectingHook() {
  const hook = spyHook()
  hook.ownReconnected = vi.fn()
  hook.reconnected = hook.ownReconnected
  return hook
}

describe("a socket reconnect re-reports, like a mount (item 1)", () => {
  it("a tab holding the marker pushes call_tab_held again, after its own reconnected()", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = reconnectingHook()
    await attach(hook, win, fakeDoc())
    hook.calls.length = 0

    hook.reconnected()
    expect(hook.ownReconnected).toHaveBeenCalledTimes(1)
    expect(hook.calls).toEqual([[TAB_EVENT, { room_name: "space-abc", has_room: false }]])
  })

  it("a tab without the marker pushes no call_tab_held on reconnect", async () => {
    const hook = reconnectingHook()
    await attach(hook, fakeWin(), fakeDoc())
    hook.reconnected()
    expect(hook.calls.filter(([e]) => e === TAB_EVENT)).toEqual([])
    expect(hook.ownReconnected).toHaveBeenCalledTimes(1)
  })

  it("the wrap happens once per hook", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = reconnectingHook()
    await attach(hook, win, fakeDoc())
    await attach(hook, win, fakeDoc())
    hook.calls.length = 0
    hook.reconnected()
    expect(hook.calls.filter(([e]) => e === TAB_EVENT)).toHaveLength(1)
    expect(hook.ownReconnected).toHaveBeenCalledTimes(1)
  })

  it("re-reads the plugin on reconnect", async () => {
    const plugin = fakePlugin({ phase: "connected", meetingId: "m-7", mic: true, camera: false })
    const hook = reconnectingHook()
    await attach(hook, fakeWin({ plugin }), fakeDoc())
    hook.calls.length = 0
    await hook.reconnected()
    await flush()
    expect(hook.calls).toEqual([[NATIVE_EVENT, { meeting_id: "m-7", mic: true, camera: false }]])
  })
})

describe("call_not_held: no marker, no plugin, said at once (item 3)", () => {
  it("on the meeting page, with neither, reports it on mount", async () => {
    const hook = spyHook()
    await attach(hook, fakeWin(), statusDoc())
    expect(hook.calls.filter(([e]) => e === NOT_HELD_EVENT)).toEqual([[NOT_HELD_EVENT, {}]])
  })

  it("and again on a reconnect", async () => {
    const hook = reconnectingHook()
    await attach(hook, fakeWin(), statusDoc())
    hook.calls.length = 0
    hook.reconnected()
    expect(hook.calls.filter(([e]) => e === NOT_HELD_EVENT)).toEqual([[NOT_HELD_EVENT, {}]])
  })

  it("a tab with the marker does not report it", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = spyHook()
    await attach(hook, win, statusDoc())
    expect(hook.calls.filter(([e]) => e === NOT_HELD_EVENT)).toEqual([])
  })

  it("a page with the app's plugin does not report it (the plugin answers instead)", async () => {
    const hook = spyHook()
    await attach(hook, fakeWin({ plugin: fakePlugin({ phase: "idle" }) }), statusDoc())
    expect(hook.calls.filter(([e]) => e === NOT_HELD_EVENT)).toEqual([])
  })

  it("a page without the status line (chat) does not report it", async () => {
    const hook = spyHook()
    await attach(hook, fakeWin(), fakeDoc())
    expect(hook.calls.filter(([e]) => e === NOT_HELD_EVENT)).toEqual([])
  })
})

// Task 01a2bd9f, Moore's round 2 must 2: a reload keeps the marker and
// usually lands on Join. Left there, the marker took the call the person
// later joined on computer B, at tab A's next reload or reconnect. A page
// without its own Room that the server refuses clears its marker.
describe("a refused marker on a page with no Room is cleared", () => {
  // The call client as LiveView builds it, answering `call_tab_held` with
  // the server's reply (`held`).
  function replyingHook(held) {
    const hook = reconnectingHook()
    hook.held = held
    hook.pushEvent = (event, payload, onReply) => {
      hook.calls.push([event, payload])
      if (event === TAB_EVENT && typeof onReply === "function") onReply({ held: hook.held })
    }
    return hook
  }

  it("A reloads and lands on Join, B joins, A reconnects, A reloads: A never reports the marker again", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")

    // A's reload: no Room on the page; the server refuses (the leave landed).
    const a = replyingHook(false)
    await attach(a, win, statusDoc())
    expect(a.calls[0]).toEqual([TAB_EVENT, { room_name: "space-abc", has_room: false }])
    expect(readMarker(win)).toBe(null)
    // It can never restore, so the page offers Rejoin at once.
    expect(a.calls.map(([e]) => e)).toEqual([TAB_EVENT, NOT_HELD_EVENT])

    // B joins on another computer (the server would now accept the marker).
    a.held = true
    a.calls.length = 0
    a.reconnected()
    expect(a.calls.filter(([e]) => e === TAB_EVENT)).toEqual([])

    // A reloads again: a new call client on the same tab.
    const again = replyingHook(true)
    await attach(again, win, statusDoc())
    expect(again.calls.filter(([e]) => e === TAB_EVENT)).toEqual([])
  })

  it("a page that still has its Room keeps its marker when refused (its report is kept for a restore)", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    win.__livekit_room = room("space-abc")
    const hook = replyingHook(false)
    await attach(hook, win, statusDoc())

    expect(hook.calls[0][0]).toBe(TAB_EVENT)
    expect(hook.calls[0][1]).toMatchObject({ room_name: "space-abc", has_room: true })
    expect(readMarker(win)).toBe("space-abc")
    expect(hook.calls.map(([e]) => e)).toEqual([TAB_EVENT])
  })

  it("an accepted restore keeps the marker", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = replyingHook(true)
    await attach(hook, win, statusDoc())
    expect(readMarker(win)).toBe("space-abc")
  })

  it("no reply (an older server) clears nothing", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = reconnectingHook()
    await attach(hook, win, statusDoc())
    expect(readMarker(win)).toBe("space-abc")
  })
})

// Task 01a2bd9f round 2 browser check (7004 step 5): after a server restart
// the restore had no committed mic (the call state is gone), so it entered
// "Mic off" while this tab's Room was publishing the mic, and every toggle
// after that was inverted. A page that still has its Room says what that
// Room's mic and camera ARE.
describe("a page with its Room reports that Room's mic and camera", () => {
  function roomWith(mic, camera) {
    return { name: "space-abc", localParticipant: { identity: "user:u-1", isMicrophoneEnabled: mic, isCameraEnabled: camera } }
  }

  it("mic on, camera off: sent with the marker", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    win.__livekit_room = roomWith(true, false)
    const hook = spyHook()
    await attach(hook, win, fakeDoc())
    expect(hook.calls[0]).toEqual([TAB_EVENT, { room_name: "space-abc", has_room: true, mic: true, camera: false }])
  })

  it("mic off, camera on", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    win.__livekit_room = roomWith(false, true)
    const hook = spyHook()
    await attach(hook, win, fakeDoc())
    expect(hook.calls[0][1]).toMatchObject({ mic: false, camera: true })
  })

  it("a page without its Room sends no mic or camera (nothing confirmed)", async () => {
    const win = fakeWin()
    win.sessionStorage.setItem(MARKER_KEY, "space-abc")
    const hook = spyHook()
    await attach(hook, win, fakeDoc())
    expect(hook.calls[0][1]).toEqual({ room_name: "space-abc", has_room: false })
  })
})

// Task 01a2bd9f round 2 probe (7005, plugin path): the native call came back
// on its own before Rejoin, so the repeat join answered already_in_call.
// The plugin sends no event for that (it emits only on mic/camera changes,
// callEnded and app state), so the status line's watcher still held its
// read from the drop and said unknown after its grace: "Checking call
// status" for good while state() reported connected. The call client's
// native_call_attached makes the watcher read the plugin again.
describe("native_call_attached re-reads the plugin for the status line", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())
  const ticks = async () => {
    for (let i = 0; i < 20; i++) await Promise.resolve()
  }

  it("a call that came back with no event is connected after the attach, never unknown", async () => {
    const plugin = fakePlugin({ phase: "ended(remoteEnded)", meetingId: null, mic: true, camera: false })
    const win = fakeWin({ plugin })
    win.Capacitor.isNativePlatform = () => true
    const hook = spyHook()
    await attach(hook, win, statusDoc())
    await ticks()

    // The call is back; nothing tells the page. The repeat join attaches.
    plugin.current = { phase: "connected", meetingId: "m-1", mic: true, camera: false }
    hook.pushEvent("native_call_attached", { capabilities: { mic: true }, mic: true, camera: false })
    await ticks()
    vi.advanceTimersByTime(20_000)
    await ticks()

    expect(hook.calls.filter(([e, p]) => e === CONN_EVENT && p.state === "unknown")).toEqual([])
  })
})
