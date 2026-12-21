import {describe, it, expect, beforeEach} from "vitest"
import {installReconnectNow, MIN_GAP_MS} from "../../js/lib/reconnect_now.js"

/**
 * Reconnect at once on foreground and network return (task 01a296f2 stage 2,
 * ./js/lib/reconnect_now.js). The fake socket mirrors the parts of Phoenix's
 * Socket the module touches: connectionState/isConnected, closeWasClean,
 * reconnectTimer.reset, and teardown(callback) -> connect().
 */

function fakeSocket() {
  const s = {
    state: "closed",
    closeWasClean: false,
    connects: 0,
    resets: 0,
    teardowns: 0,
    connectionState() {
      return this.state
    },
    isConnected() {
      return this.state === "open"
    },
    reconnectTimer: {
      reset() {
        s.resets += 1
      },
    },
    teardown(cb) {
      s.teardowns += 1
      cb && cb()
    },
    connect() {
      s.connects += 1
      s.state = "connecting"
    },
  }
  return s
}

function fakeTarget() {
  const listeners = {}
  return {
    visibilityState: "visible",
    addEventListener: (t, fn) => (listeners[t] ||= []).push(fn),
    removeEventListener: (t, fn) => {
      listeners[t] = (listeners[t] || []).filter((f) => f !== fn)
    },
    fire: (t, e = {}) => (listeners[t] || []).forEach((fn) => fn(e)),
  }
}

describe("reconnect_now", () => {
  let socket, win, doc, clock, held, api
  beforeEach(() => {
    socket = fakeSocket()
    win = fakeTarget()
    doc = fakeTarget()
    clock = 10_000
    held = false
    api = installReconnectNow({socket: () => socket, win, doc, now: () => clock, isHeld: () => held})
  })

  it("`online` while disconnected makes exactly one connect, through teardown, with the backoff reset", () => {
    win.fire("online")
    expect(socket.connects).toBe(1)
    expect(socket.teardowns).toBe(1)
    expect(socket.resets).toBe(1)
  })

  it("three events within 1 s make one connect", () => {
    win.fire("online")
    socket.state = "closed" // the attempt failed fast; still inside the 1 s window
    clock += 300
    doc.fire("visibilitychange")
    clock += 300
    doc.fire("resume")
    expect(socket.connects).toBe(1)

    // After the window, a new event may try again.
    clock += MIN_GAP_MS
    doc.fire("resume")
    expect(socket.connects).toBe(2)
  })

  it("an event while connected or connecting makes none", () => {
    socket.state = "open"
    win.fire("online")
    doc.fire("resume")
    socket.state = "connecting"
    clock += 5000
    win.fire("online")
    doc.fire("visibilitychange")
    expect(socket.connects).toBe(0)
    expect(socket.teardowns).toBe(0)
  })

  it("a clean close (a deliberate disconnect) makes none", () => {
    socket.closeWasClean = true
    win.fire("online")
    doc.fire("resume")
    win.fire("pageshow", {persisted: true})
    expect(socket.connects).toBe(0)
  })

  it("resume, persisted pageshow and visible each reconnect; a non-persisted pageshow and hidden do not", () => {
    const fire = [
      () => doc.fire("resume"),
      () => win.fire("pageshow", {persisted: true}),
      () => doc.fire("visibilitychange"),
    ]
    for (const f of fire) {
      socket.state = "closed"
      clock += MIN_GAP_MS
      f()
    }
    expect(socket.connects).toBe(3)

    socket.state = "closed"
    clock += MIN_GAP_MS
    win.fire("pageshow", {persisted: false})
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
    expect(socket.connects).toBe(3)
  })

  it("does nothing while reload_guard holds a busy upload", () => {
    held = true
    win.fire("online")
    expect(socket.connects).toBe(0)
    held = false
    win.fire("online")
    expect(socket.connects).toBe(1)
  })

  it("dispose removes the listeners", () => {
    api.dispose()
    win.fire("online")
    expect(socket.connects).toBe(0)
  })
})
