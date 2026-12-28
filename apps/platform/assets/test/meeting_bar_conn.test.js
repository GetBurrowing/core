import { describe, it, expect, vi, beforeEach, afterEach } from "vitest"
import { CONNECT_GRACE_MS, SETTLE_MS, classify, nativeCall, watch } from "../js/lib/meeting_bar_conn.js"
import * as island from "../js/meeting_bar_conn_island.js"

// Task 01a2ba9f stage 3: the in-call strip says only what the page can see
// of the call. The server's MeetingState row outlives the media, so a page
// that loaded with no Room must not read "In call · Microphone on".

function fakeWin({ room = null, native = false, online = true } = {}) {
  const win = new EventTarget()
  win.__livekit_room = room
  win.__livekitRoom = room
  win.navigator = { onLine: online }
  if (native) {
    win.Capacitor = {
      isNativePlatform: () => true,
      Plugins: { BurrowMeetings: { state: async () => ({ mic: true, camera: false }) } },
    }
  }
  return win
}

function fakeDoc({ recovering = false } = {}) {
  const doc = new EventTarget()
  doc.getElementById = (id) =>
    id === "meeting-connection-banner" && recovering ? { _owner: { _connLost: true } } : null
  return doc
}

const room = (state) => ({ state })

function run(win, doc = fakeDoc()) {
  const pushes = []
  const stop = watch(win, doc, (event, payload) => pushes.push([event, payload]))
  return { pushes, stop }
}

beforeEach(() => vi.useFakeTimers())
afterEach(() => vi.useRealTimers())

describe("the connect grace", () => {
  it("is livekit-client's own connect timeout (15 s)", () => {
    expect(CONNECT_GRACE_MS).toBe(15000)
    expect(SETTLE_MS).toBeLessThan(CONNECT_GRACE_MS)
  })
})

describe("room absent on mount", () => {
  it("says nothing during a normal connect, then unknown once the grace is over", () => {
    const win = fakeWin()
    const { pushes, stop } = run(win)

    // A normal join: no "Call status unavailable" flash at any point inside
    // the grace.
    vi.advanceTimersByTime(CONNECT_GRACE_MS - 1)
    expect(pushes).toEqual([])

    vi.advanceTimersByTime(1)
    expect(pushes).toEqual([["meeting_bar_conn", { state: "unknown" }]])
    stop()
  })

  it("a Room that connects inside the grace never shows unknown", () => {
    const win = fakeWin()
    const { pushes, stop } = run(win)

    vi.advanceTimersByTime(3000)
    win.__livekit_room = room("connected")
    win.dispatchEvent(new CustomEvent("livekit:room-connected"))
    vi.advanceTimersByTime(CONNECT_GRACE_MS * 2)

    // The server already renders connected: nothing to say.
    expect(pushes).toEqual([])
    stop()
  })

  it("a Room that connects after unknown takes the strip back to connected", () => {
    const win = fakeWin()
    const { pushes, stop } = run(win)
    vi.advanceTimersByTime(CONNECT_GRACE_MS)

    win.__livekit_room = room("connected")
    win.dispatchEvent(new CustomEvent("livekit:room-connected"))

    expect(pushes.map(([, p]) => p.state)).toEqual(["unknown", "connected"])
    stop()
  })

  it("a dead Room still pinned from before is a loss, not an unknown", () => {
    const win = fakeWin({ room: room("disconnected") })
    const { pushes, stop } = run(win)
    vi.advanceTimersByTime(CONNECT_GRACE_MS)

    expect(pushes).toEqual([["meeting_bar_conn", { state: "lost", reconnect: true }]])
    stop()
  })
})

describe("Room present", () => {
  it("is connected, and nothing is pushed (the server renders connected)", () => {
    const win = fakeWin({ room: room("connected") })
    const { pushes, stop } = run(win)
    vi.advanceTimersByTime(CONNECT_GRACE_MS * 2)

    expect(classify(win, fakeDoc())).toEqual({ state: "connected" })
    expect(pushes).toEqual([])
    stop()
  })

  it("a Room still reconnecting is undecided: the reconnect contract shows it", () => {
    const win = fakeWin({ room: room("reconnecting") })
    expect(classify(win, fakeDoc())).toBe(null)
    const { pushes, stop } = run(win)
    vi.advanceTimersByTime(CONNECT_GRACE_MS * 2)
    expect(pushes).toEqual([])
    stop()
  })
})

describe("Room disconnects", () => {
  it("is lost once the settle passes, with Reconnect available online", () => {
    const win = fakeWin({ room: room("connected") })
    const { pushes, stop } = run(win)

    win.__livekit_room = null
    win.__livekitRoom = null
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    vi.advanceTimersByTime(SETTLE_MS - 1)
    expect(pushes).toEqual([])

    vi.advanceTimersByTime(1)
    expect(pushes).toEqual([["meeting_bar_conn", { state: "lost", reconnect: true }]])
    stop()
  })

  it("the watchdog's disconnected on a dead pinned Room is lost AT ONCE (no connected flash)", () => {
    // Measured against a stopped LiveKit on /tasks: the Room stays pinned in
    // state "disconnected" (no call client to unpin it). Every deliberate
    // leave unpins first, so this can only be a drop: no settle wait, during
    // which the strip read "Microphone on" over a dead call.
    const win = fakeWin({ room: room("connected") })
    const doc = fakeDoc()
    const { pushes, stop } = run(win, doc)

    win.__livekit_room.state = "disconnected"
    doc.dispatchEvent(new CustomEvent("livekit:state", { detail: { state: "disconnected" } }))

    expect(pushes).toEqual([["meeting_bar_conn", { state: "lost", reconnect: true }]])
    vi.advanceTimersByTime(SETTLE_MS * 2)
    expect(pushes.length).toBe(1)
    stop()
  })

  it("a dead pinned Room after a deliberate leave is still not a loss", () => {
    const win = fakeWin({ room: room("connected") })
    win.__meetingPresence = { state: () => ({ explicitLeave: true }) }
    const doc = fakeDoc()
    const { pushes, stop } = run(win, doc)

    win.__livekit_room.state = "disconnected"
    doc.dispatchEvent(new CustomEvent("livekit:state", { detail: { state: "disconnected" } }))
    vi.advanceTimersByTime(SETTLE_MS * 2)

    expect(pushes).toEqual([])
    stop()
  })

  it("offline: lost with reconnection unavailable, then available back online", () => {
    const win = fakeWin({ room: room("connected") })
    const { pushes, stop } = run(win)

    win.navigator.onLine = false
    win.__livekit_room = win.__livekitRoom = null
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    vi.advanceTimersByTime(SETTLE_MS)
    expect(pushes.at(-1)).toEqual(["meeting_bar_conn", { state: "lost", reconnect: false }])

    win.navigator.onLine = true
    win.dispatchEvent(new Event("online"))
    expect(pushes.at(-1)).toEqual(["meeting_bar_conn", { state: "lost", reconnect: true }])
    stop()
  })

  it("a deliberate leave the page noted is not a loss", () => {
    const win = fakeWin({ room: room("connected") })
    win.__meetingPresence = { state: () => ({ explicitLeave: true }) }
    const { pushes, stop } = run(win)

    win.__livekit_room = win.__livekitRoom = null
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    vi.advanceTimersByTime(SETTLE_MS * 4)

    expect(pushes).toEqual([])
    stop()
  })

  it("the strip going away (a leave, an end) cancels the pending loss", () => {
    const win = fakeWin({ room: room("connected") })
    const { pushes, stop } = run(win)

    win.__livekit_room = win.__livekitRoom = null
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    stop()
    vi.advanceTimersByTime(SETTLE_MS * 4)

    expect(pushes).toEqual([])
  })

  it("while the call client is retrying its Room the strip stands back", () => {
    const win = fakeWin({ room: room("connected") })
    const doc = fakeDoc({ recovering: true })
    const { pushes, stop } = run(win, doc)

    win.__livekit_room.state = "disconnected"
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    vi.advanceTimersByTime(SETTLE_MS * 4)

    expect(pushes).toEqual([])
    stop()
  })

  it("a reconnect inside the settle is no loss at all", () => {
    const win = fakeWin({ room: room("connected") })
    const { pushes, stop } = run(win)

    win.__livekit_room = win.__livekitRoom = null
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    vi.advanceTimersByTime(SETTLE_MS / 2)
    win.__livekit_room = room("connected")
    win.dispatchEvent(new CustomEvent("livekit:room-connected"))
    vi.advanceTimersByTime(SETTLE_MS * 4)

    expect(pushes).toEqual([])
    stop()
  })
})

// Moore point 5: the reporter's device. Inside the iPhone app the call is
// the native plugin's (CallKit); there is never a web Room, so a null
// window.__livekit_room is normal there.
describe("the iPhone app's native call", () => {
  it("is detected the way the strip's nativeCallOwnsMedia detects it", () => {
    expect(nativeCall(fakeWin({ native: true }))).toBe(true)
    expect(nativeCall(fakeWin())).toBe(false)
    const notNative = fakeWin()
    notNative.Capacitor = { isNativePlatform: () => false, Plugins: { BurrowMeetings: {} } }
    expect(nativeCall(notNative)).toBe(false)
  })

  it("with no web Room stays connected: never unknown, after any wait", () => {
    const win = fakeWin({ native: true })
    const { pushes, stop } = run(win)
    vi.advanceTimersByTime(CONNECT_GRACE_MS * 4)

    expect(pushes.every(([, p]) => p.state === "connected")).toBe(true)
    expect(pushes.some(([, p]) => p.state === "unknown" || p.state === "lost")).toBe(false)
    stop()
  })

  it("a web Room disconnect event inside the app is not a loss", () => {
    const win = fakeWin({ native: true })
    const { pushes, stop } = run(win)
    win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
    vi.advanceTimersByTime(SETTLE_MS * 4)

    expect(pushes.some(([, p]) => p.state !== "connected")).toBe(false)
    stop()
  })
})

describe("the island", () => {
  it("exposes watch on window for the loader", () => {
    // Stage 4 wraps the watcher with the strip-inset tracker.
    expect(typeof island.watch).toBe("function")
  })

  it("takes every listener back off on stop", () => {
    const win = fakeWin()
    const doc = fakeDoc()
    const removeWin = vi.spyOn(win, "removeEventListener")
    const removeDoc = vi.spyOn(doc, "removeEventListener")
    const { stop } = run(win, doc)
    stop()
    expect(removeWin.mock.calls.map(([e]) => e).sort()).toEqual(
      ["livekit:room-connected", "livekit:room-disconnected", "offline", "online"].sort(),
    )
    expect(removeDoc.mock.calls.map(([e]) => e)).toEqual(["livekit:state"])
  })
})
