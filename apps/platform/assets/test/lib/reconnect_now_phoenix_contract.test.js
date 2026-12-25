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
 */

const SOCKET_METHODS = ["connect", "connectionState", "isConnected", "getSession", "replaceTransport", "transportConnect", "teardown"]
const SOCKET_FIELDS = ["closeWasClean", "primaryPassedHealthCheck", "transport", "reconnectTimer"]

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
})
