import {describe, it, expect, vi, afterEach} from "vitest"
// The REAL phoenix package the app bundles. app.js imports bare "phoenix",
// which esbuild resolves through NODE_PATH (config/config.exs) to
// apps/platform/deps/phoenix, whose package.json `exports.import` is
// priv/static/phoenix.mjs. This resolves the same package by its directory.
import {Socket, LongPoll} from "../../../deps/phoenix"
import {installReconnectNow} from "../../js/lib/reconnect_now.js"

/**
 * reconnect_now.js (task 01a296f2) reaches into Phoenix's Socket and LongPoll
 * internals that are not public API. mix.exs allows phoenix ~> 1.8.4, so a
 * minor bump that renames one of them must fail here, not silently stop the
 * reconnect. Every member reconnect_now.js touches is listed below; keep the
 * two in step (grep reconnect_now.js for `s.` and `c.`).
 */

const SOCKET_METHODS = ["connect", "connectionState", "isConnected", "getSession", "replaceTransport", "transportConnect"]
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

/**
 * The member lists above only say the names still exist. This runs the real
 * module against the real bundled Socket (task 01a2abf4 stage 1): a client
 * release can keep every name and still change what they do together, and
 * then a wake would leave the socket closed with nothing failing above.
 * Only the transport is a fake, so nothing touches the network.
 */
describe("installReconnectNow against the bundled Socket", () => {
  afterEach(() => vi.useRealTimers())

  it("one attempt() opens exactly one new transport and leaves the socket connecting", () => {
    // Fake timers: connect() arms Phoenix's long-poll fallback timer.
    vi.useFakeTimers()
    const built = []
    class FakeTransport {
      constructor() {
        this.readyState = 0 // connecting
        built.push(this)
      }
      close() {
        this.readyState = 3 // closed
        if (typeof this.onclose === "function") this.onclose({code: 1006})
      }
    }
    // As app.js builds it: the websocket first, long-poll as the fallback.
    const s = new Socket("ws://app.test/live", {transport: FakeTransport, longPollFallbackMs: 2500})
    s.connect()
    expect(built).toHaveLength(1)
    // The drop: the transport is dead and nothing closed it on purpose.
    built[0].readyState = 3
    expect(s.isConnected()).toBe(false)
    expect(s.closeWasClean).toBe(false)

    const target = {addEventListener() {}, removeEventListener() {}}
    const reconnectNow = installReconnectNow({
      socket: () => s,
      win: target,
      doc: {...target, visibilityState: "visible"},
      now: () => 10_000,
      WebSocketClass: FakeTransport,
    })
    try {
      expect(reconnectNow.attempt("online")).toBe("online")
      expect(built).toHaveLength(2)
      expect(s.conn).toBe(built[1])
      expect(s.connectionState()).toBe("connecting")
      expect(s.transport).toBe(FakeTransport)
    } finally {
      reconnectNow.dispose()
      vi.clearAllTimers()
    }
  })
})
