import {describe, it, expect} from "vitest"
// The REAL phoenix package the app bundles. app.js imports bare "phoenix",
// which esbuild resolves through NODE_PATH (config/config.exs) to
// apps/platform/deps/phoenix, whose package.json `exports.import` is
// priv/static/phoenix.mjs. This resolves the same package by its directory.
import {Socket, LongPoll} from "../../../deps/phoenix"

/**
 * reconnect_now.js (task 01a296f2) reaches into Phoenix's Socket and LongPoll
 * internals that are not public API. mix.exs allows phoenix ~> 1.8.4, so a
 * minor bump that renames one of them must fail here, not silently stop the
 * reconnect. Every member reconnect_now.js touches is listed below; keep the
 * two in step (grep reconnect_now.js for `s.` and `c.`).
 *
 * Task 01a2ab9f stage 4 added `dropDead` (the drop of a conn the wake probe
 * found dead), which leans on three more internals at one place:
 * clearHeartbeats, pendingHeartbeatRef and triggerChanError. wake_probe.js
 * itself uses public Socket API only (isConnected, makeRef, push, onMessage,
 * off) and reads `conn` for identity; those are pinned at the end.
 */

const SOCKET_METHODS = [
  "connect",
  "connectionState",
  "isConnected",
  "getSession",
  "replaceTransport",
  "transportConnect",
  "teardown",
  // dropDead
  "clearHeartbeats",
  "triggerChanError",
  // wake_probe.js
  "makeRef",
  "push",
  "onMessage",
  "off",
]
const SOCKET_FIELDS = ["closeWasClean", "primaryPassedHealthCheck", "transport", "reconnectTimer", "pendingHeartbeatRef"]

function socket() {
  // An absolute endpoint: a relative one reads window.location.
  return new Socket("ws://app.test/live", {longPollFallbackMs: 2500})
}

describe("the Phoenix internals reconnect_now.js relies on", () => {
  it.each(SOCKET_METHODS)("Socket#%s is a method", (name) => {
    expect(typeof Socket.prototype[name]).toBe("function")
  })

  it.each(SOCKET_FIELDS)("a Socket has the field %s", (name) => {
    expect(Object.prototype.hasOwnProperty.call(socket(), name)).toBe(true)
  })

  it("reconnectTimer.reset exists", () => {
    expect(typeof socket().reconnectTimer.reset).toBe("function")
  })

  it("transportConnect creates `conn` and wires its four handlers (the ones abandon() replaces)", () => {
    const s = socket()
    class FakeTransport {}
    s.transport = FakeTransport
    s.transportConnect()
    expect(s.conn).toBeInstanceOf(FakeTransport)
    for (const h of ["onopen", "onerror", "onmessage", "onclose"]) expect(typeof s.conn[h]).toBe("function")
  })

  it("teardown ends by calling its callback, at once when there is no conn (reconnect_now wraps that callback)", () => {
    const s = socket()
    let calls = 0
    s.teardown(() => (calls += 1))
    expect(calls).toBe(1)
    expect(String(Socket.prototype.teardown)).toContain("waitForSocketClosed")
  })

  it("the heartbeat timeout's teardown ends by scheduling a backoff retry, and the retry tears down and connects (why reconnect_now cancels it)", () => {
    expect(String(Socket.prototype.heartbeatTimeout)).toMatch(/teardown\(\(\) => this\.reconnectTimer\.scheduleTimeout\(\)/)
    expect(String(socket().reconnectTimer.callback)).toMatch(/teardown\(\(\) => this\.connect\(\)\)/)
  })

  it("connect does nothing while a conn exists (why the connect after a teardown cannot double an attempt made meanwhile)", () => {
    const s = socket()
    let made = 0
    s.transport = class {
      constructor() {
        made += 1
      }
    }
    s.connect()
    s.connect()
    clearTimeout(s.fallbackTimer)
    expect(made).toBe(1)
  })

  it("the memorized fallback key is phx:fallback:LongPoll", () => {
    expect(socket().transportName(LongPoll)).toBe("LongPoll")
    expect(String(Socket.prototype.connectWithFallback)).toContain("phx:fallback:")
  })

  it("LongPoll#closeAndRetry leaves readyState connecting (why 'connecting' is not a fresh open)", () => {
    const conn = {readyState: 3, close() {}}
    LongPoll.prototype.closeAndRetry.call(conn, 1011, "internal server error", false)
    expect(conn.readyState).toBe(0) // SOCKET_STATES.connecting
  })

  it("LongPoll#close reports through the conn's onclose (why abandon() replaces it first)", () => {
    let calls = 0
    const conn = {reqs: new Set(), onclose: () => (calls += 1)}
    LongPoll.prototype.close.call(conn)
    expect(calls).toBe(1)
  })

  describe("what dropDead leans on (task 01a2ab9f stage 4)", () => {
    it("`conn` can be assigned null, reads back null, and connect() then starts a new transport (abandon() does this)", () => {
      const s = socket()
      let made = 0
      s.transport = class {
        constructor() {
          made += 1
          this.readyState = 1
        }
      }
      s.connect()
      clearTimeout(s.fallbackTimer)
      expect(s.isConnected()).toBe(true)
      s.conn = null
      expect(s.conn).toBe(null)
      expect(s.isConnected()).toBe(false)
      s.connect()
      clearTimeout(s.fallbackTimer)
      expect(made).toBe(2)
      expect(s.conn).not.toBe(null)
    })

    it("clearHeartbeats stops both timers: the next heartbeat and the pending heartbeat's timeout", () => {
      const src = String(Socket.prototype.clearHeartbeats)
      expect(src).toContain("this.heartbeatTimer")
      expect(src).toContain("this.heartbeatTimeoutTimer")
      const s = socket()
      expect(Object.prototype.hasOwnProperty.call(s, "heartbeatTimer")).toBe(true)
      expect(Object.prototype.hasOwnProperty.call(s, "heartbeatTimeoutTimer")).toBe(true)
    })

    it("the heartbeat timeout acts only while pendingHeartbeatRef is set, and tears down whatever conn the socket has THEN (why both are cleared before a new connection opens)", () => {
      const s = socket()
      const closed = []
      const conn = {readyState: 0, bufferedAmount: 0, close: (code) => closed.push(code)}
      s.conn = conn
      s.pendingHeartbeatRef = null
      s.heartbeatTimeout()
      expect(closed).toEqual([])
      s.pendingHeartbeatRef = "7"
      s.heartbeatTimeout()
      expect(closed).toEqual([1000])
      expect(s.pendingHeartbeatRef).toBe(null)
      conn.readyState = 3
      s.reconnectTimer.reset()
    })

    it("an open resets the heartbeat by itself (so the old timers matter only while the new connection is opening)", () => {
      expect(String(Socket.prototype.onConnOpen)).toContain("this.resetHeartbeat()")
      const src = String(Socket.prototype.resetHeartbeat)
      expect(src).toContain("this.pendingHeartbeatRef = null")
      expect(src).toContain("this.clearHeartbeats()")
    })

    it("triggerChanError errors a joined channel, and an errored channel rejoins when the socket opens", () => {
      const s = socket()
      const chan = s.channel("room:1", {})
      chan.state = "joined"
      let errors = 0
      chan.onError(() => (errors += 1))
      s.triggerChanError()
      expect(errors).toBe(1)
      expect(chan.isErrored()).toBe(true)
      s.triggerChanError()
      expect(errors).toBe(1) // not twice
      let rejoins = 0
      chan.rejoin = () => (rejoins += 1)
      s.stateChangeCallbacks.open.forEach(([, callback]) => callback())
      expect(rejoins).toBe(1)
    })

    it("a channel errored while the socket is not connected schedules no rejoin of its own (why the conn is detached first)", () => {
      const s = socket()
      const chan = s.channel("room:1", {})
      chan.state = "joined"
      s.triggerChanError()
      expect(chan.rejoinTimer.timer == null).toBe(true)
    })
  })

  describe("what wake_probe.js uses", () => {
    it("push of a heartbeat frame reaches the conn when connected, with the ref from makeRef", () => {
      const s = socket()
      const sent = []
      s.conn = {readyState: 1, send: (data) => sent.push(JSON.parse(data))}
      const ref = s.makeRef()
      expect(typeof ref).toBe("string")
      s.push({topic: "phoenix", event: "heartbeat", payload: {}, ref})
      expect(sent).toEqual([[null, ref, "phoenix", "heartbeat", {}]])
    })

    it("onMessage hears EVERY decoded message, whatever its topic, and off([ref]) removes the listener", () => {
      const s = socket()
      const heard = []
      const ref = s.onMessage((msg) => heard.push(msg.topic))
      s.onConnMessage({data: JSON.stringify([null, "1", "phoenix", "phx_reply", {status: "ok"}])})
      s.onConnMessage({data: JSON.stringify([null, null, "lv:x", "diff", {}])})
      expect(heard).toEqual(["phoenix", "lv:x"])
      s.off([ref])
      s.onConnMessage({data: JSON.stringify([null, null, "lv:x", "diff", {}])})
      expect(heard.length).toBe(2)
    })

    it("a reply to a ref that is not the pending heartbeat's leaves Phoenix's own heartbeat alone", () => {
      const s = socket()
      s.pendingHeartbeatRef = "41"
      s.onConnMessage({data: JSON.stringify([null, "42", "phoenix", "phx_reply", {status: "ok"}])})
      expect(s.pendingHeartbeatRef).toBe("41")
      s.onConnMessage({data: JSON.stringify([null, "41", "phoenix", "phx_reply", {status: "ok"}])})
      expect(s.pendingHeartbeatRef).toBe(null)
      s.clearHeartbeats()
    })

    it("the LongPoll transport sends no regular heartbeat (skipHeartbeat), so the probe's push is the only one there", () => {
      expect(String(LongPoll)).toContain("this.skipHeartbeat = true")
      expect(String(Socket.prototype.resetHeartbeat)).toContain("skipHeartbeat")
    })
  })
})
