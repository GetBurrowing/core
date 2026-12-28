import { describe, it, expect, vi, beforeEach } from "vitest"
import {
  attach,
  MARKER_KEY,
  NATIVE_EVENT,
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

function fakeHook() {
  return { el: { isConnected: true }, pushEvent: vi.fn() }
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

    expect(hook.pushEvent).toHaveBeenCalledWith(NATIVE_EVENT, {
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
      expect(hook.pushEvent).not.toHaveBeenCalled()
    })
  }

  it("re-reads when the page becomes visible and when the app comes back to the foreground", async () => {
    const plugin = fakePlugin({ phase: "idle" })
    const win = fakeWin({ plugin })
    const doc = fakeDoc()
    const hook = fakeHook()
    await attach(hook, win, doc)
    expect(plugin.state).toHaveBeenCalledTimes(1)
    expect(hook.pushEvent).not.toHaveBeenCalled()

    plugin.current = { phase: "connected", meetingId: "m-7", mic: true, camera: false }
    doc.visibilityState = "visible"
    doc.fire("visibilitychange")
    await flush()
    expect(plugin.state).toHaveBeenCalledTimes(2)
    expect(hook.pushEvent).toHaveBeenLastCalledWith(NATIVE_EVENT, {
      meeting_id: "m-7",
      mic: true,
      camera: false,
    })

    plugin.emit("appStateChanged", { active: true })
    await flush()
    expect(plugin.state).toHaveBeenCalledTimes(3)
    expect(hook.pushEvent).toHaveBeenCalledTimes(2)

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
    expect(first.pushEvent).toHaveBeenCalledTimes(1)
    expect(second.pushEvent).toHaveBeenCalledTimes(2)
    expect(plugin.addListener).toHaveBeenCalledTimes(1)
  })

  it("with no plugin nothing is read or pushed", async () => {
    const hook = fakeHook()
    const doc = fakeDoc()
    await attach(hook, fakeWin(), doc)
    doc.fire("visibilitychange")
    await flush()
    expect(hook.pushEvent).not.toHaveBeenCalled()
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
    expect(hook.pushEvent).toHaveBeenCalledWith(TAB_EVENT, { room_name: "space-abc" })
  })

  it("a tab without the marker pushes nothing", async () => {
    const hook = fakeHook()
    await attach(hook, win, fakeDoc())
    expect(hook.pushEvent).not.toHaveBeenCalled()
  })

  it("a window without sessionStorage pushes nothing and does not throw", async () => {
    const bare = fakeTarget()
    const hook = fakeHook()
    await attach(hook, bare, fakeDoc())
    bare.fire("livekit:room-connected", { detail: { room: room("space-abc") } })
    expect(hook.pushEvent).not.toHaveBeenCalled()
  })
})
