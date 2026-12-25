import {describe, it, expect, vi, afterEach, beforeAll, afterAll} from "vitest"
// The REAL phoenix package the app bundles. app.js imports bare "phoenix",
// which esbuild resolves through NODE_PATH (config/config.exs) to
// apps/platform/deps/phoenix, whose package.json `exports.import` is
// priv/static/phoenix.mjs. This resolves the same package by its directory.
import {Socket, LongPoll} from "../../../deps/phoenix"
import {installReconnectNow} from "../../js/lib/reconnect_now.js"

/**
 * reconnect_now.js (task 01a296f2) reaches into Phoenix's Socket and LongPoll
 * internals that are not public API. mix.exs allows phoenix ~> 1.8.19, so a
 * minor bump that renames one of them must fail here, not silently stop the
 * reconnect. Every member reconnect_now.js touches is listed below; keep the
 * two in step (grep reconnect_now.js for `s.` and `c.`).
 *
 * Since 1.8.19 (task 01a2abf4) `conn` is a getter over `connection`, the
 * socket's wrapper around the transport, and connect() does nothing while a
 * connection is there that is not `ended`. abandon() therefore sets
 * `connection` to null.
 */

const SOCKET_METHODS = ["connect", "connectionState", "isConnected", "getSession", "replaceTransport", "transportConnect"]
const SOCKET_FIELDS = ["closeWasClean", "primaryPassedHealthCheck", "transport", "reconnectTimer", "connection"]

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

  it("`conn` is read-only and returns the transport of `connection`, which starts not `ended`", () => {
    const s = socket()
    expect(s.connection).toBe(null)
    expect(s.conn).toBe(null)
    const conn = Object.getOwnPropertyDescriptor(Socket.prototype, "conn")
    expect(typeof conn.get).toBe("function")
    expect(conn.set).toBe(undefined)
    class FakeTransport {}
    s.transport = FakeTransport
    s.transportConnect()
    expect(s.connection.transport).toBe(s.conn)
    expect(s.connection.ended).toBe(false)
  })

  it("connect() opens nothing while a connection is there and not ended, and opens one once it is dropped", () => {
    vi.useFakeTimers()
    try {
      const built = []
      class FakeTransport {
        constructor() {
          built.push(this)
        }
        close() {}
      }
      const s = new Socket("ws://app.test/live", {transport: FakeTransport})
      s.connect()
      s.connect()
      expect(built).toHaveLength(1)
      s.connection.ended = true
      s.connection = null
      s.connect()
      expect(built).toHaveLength(2)
    } finally {
      vi.clearAllTimers()
      vi.useRealTimers()
    }
  })

  it("the memorized fallback key is phx:fallback:LongPoll", () => {
    expect(socket().transportName(LongPoll)).toBe("LongPoll")
    expect(String(Socket.prototype.connectWithFallback)).toContain("phx:fallback:")
  })

  // A real LongPoll instance; its first poll is a 0 ms timer that never runs here.
  function longPoll() {
    const conn = new LongPoll("ws://app.test/live/websocket")
    conn.errors = []
    conn.closes = []
    conn.onerror = (e) => conn.errors.push(e)
    conn.onclose = (e) => conn.closes.push(e)
    return conn
  }

  it("LongPoll#closeAndRetry leaves readyState connecting (why 'connecting' is not a fresh open)", () => {
    vi.useFakeTimers()
    try {
      const conn = longPoll()
      conn.readyState = 1 // open: a session that was polling
      conn.closeAndRetry("failed", 1011, "internal server error", false)
      expect(conn.readyState).toBe(0) // SOCKET_STATES.connecting
      expect(conn.errors).toEqual(["failed"])
      expect(conn.closes).toHaveLength(1)
    } finally {
      vi.clearAllTimers()
      vi.useRealTimers()
    }
  })

  it("LongPoll#close reports through the conn's onclose (why abandon() replaces it first)", () => {
    vi.useFakeTimers()
    try {
      const conn = longPoll()
      conn.close()
      expect(conn.closes).toHaveLength(1)
      expect(conn.readyState).toBe(3) // SOCKET_STATES.closed
    } finally {
      vi.clearAllTimers()
      vi.useRealTimers()
    }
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

/**
 * One wake, Phoenix's handlers and ours together (task 01a2abf4 stage 2).
 *
 * Since 1.8.19 the client reconnects by itself on `visibilitychange` and on
 * the document's `resume`, beside our three handlers. For every order of the
 * three events fired in one tick, in four states, this holds the bar the
 * architect set for the update (25 Dec 2026): one wake starts AT MOST TWO
 * transports, the socket is connected again within 10 seconds, and it ends on
 * the websocket, never on long-poll.
 *
 * It does NOT hold "exactly one". Two in one wake is a known fault; task
 * 01a2ab9f (one wake, one reconnect) lowers MOST_PER_WAKE to 1. MEASURED is
 * the exact count per order today, so any change to it is seen: update the
 * table when a number moves, and never above the bar. For comparison, Phoenix
 * 1.8.5 with the reconnect_now.js of that time gave 2 in every order with
 * the page hidden and 1 in every order with it visible (same harness): the
 * 2s in the two "visible" rows are new with 1.8.19, whose client acts on
 * `resume` itself.
 *
 * Phoenix binds its listeners to the `window` it finds when the module is
 * loaded, so this block loads its own copy of the client with a fake one.
 */
describe("one wake with Phoenix's own handlers beside ours", () => {
  const MOST_PER_WAKE = 2
  // Transports started per wake, in the order of ORDERS below.
  const MEASURED = {
    "offline 20 s, page hidden": [2, 2, 1, 1, 2, 2],
    "offline 20 s, page visible": [2, 2, 2, 2, 2, 2],
    "transport dead without a close, hidden 60 s": [2, 2, 1, 1, 2, 2],
    "transport dead without a close, visible 2 s": [1, 2, 1, 1, 2, 2],
  }
  const ORDERS = [
    ["visibilitychange", "resume", "online"],
    ["visibilitychange", "online", "resume"],
    ["resume", "visibilitychange", "online"],
    ["resume", "online", "visibilitychange"],
    ["online", "visibilitychange", "resume"],
    ["online", "resume", "visibilitychange"],
  ]

  function target() {
    const m = new Map()
    return {
      addEventListener(t, f) {
        m.set(t, (m.get(t) || []).concat(f))
      },
      removeEventListener(t, f) {
        m.set(t, (m.get(t) || []).filter((g) => g !== f))
      },
      fire(t) {
        for (const f of m.get(t) || []) f({type: t})
      },
      reset() {
        m.clear()
      },
    }
  }
  const win = target()
  const doc = target()
  win.document = doc
  const net = {up: true}

  // Long-poll requests: a POST is answered, the first GET hands out a session, later GETs hang.
  class FakeXHR {
    open(method, url) {
      this.method = method
      this.url = url
    }
    setRequestHeader() {}
    abort() {
      this.aborted = true
    }
    send() {
      const done = (obj) => {
        if (this.aborted) return
        this.readyState = 4
        this.status = 200
        this.responseText = JSON.stringify(obj)
        if (this.onreadystatechange) this.onreadystatechange()
      }
      setTimeout(() => {
        if (this.aborted) return
        if (!net.up) return this.onerror && this.onerror()
        if (this.method === "POST") return done({status: 200})
        if (!/token=[^&]+/.test(this.url)) return done({status: 410, token: "tok", messages: []})
      }, 20)
    }
  }

  // A websocket that opens 50 ms after it is built while the network is up, and fails otherwise.
  class FakeWS {
    constructor() {
      this.readyState = 0
      this.bufferedAmount = 0
      setTimeout(() => {
        if (this.readyState !== 0) return
        if (net.up) {
          this.readyState = 1
          if (this.onopen) this.onopen({})
        } else this.die()
      }, 50)
    }
    send(data) {
      const m = JSON.parse(data)
      if (m[3] !== "heartbeat") return
      setTimeout(() => {
        if (this.readyState === 1 && net.up && this.onmessage) {
          this.onmessage({data: JSON.stringify([null, m[1], "phoenix", "phx_reply", {status: "ok", response: {}}])})
        }
      }, 5)
    }
    close(code) {
      if (this.readyState >= 2) return
      this.readyState = 2
      setTimeout(() => {
        this.readyState = 3
        if (this.onclose) this.onclose({code: code || 1005})
      }, 1)
    }
    // The network going away under the socket.
    die() {
      this.readyState = 3
      if (this.onerror) this.onerror({})
      if (this.onclose) this.onclose({code: 1006})
    }
  }

  const saved = {}
  let WakeSocket

  beforeAll(async () => {
    for (const k of ["window", "document", "XMLHttpRequest"]) saved[k] = Object.getOwnPropertyDescriptor(globalThis, k)
    globalThis.window = win
    globalThis.document = doc
    globalThis.XMLHttpRequest = FakeXHR
    win.XMLHttpRequest = FakeXHR
    vi.resetModules()
    WakeSocket = (await import("../../../deps/phoenix")).Socket
  })

  afterAll(() => {
    for (const k of Object.keys(saved)) {
      if (saved[k]) Object.defineProperty(globalThis, k, saved[k])
      else delete globalThis[k]
    }
    vi.resetModules()
  })

  afterEach(() => {
    vi.clearAllTimers()
    vi.useRealTimers()
  })

  async function wake(state, order) {
    vi.useFakeTimers({now: 1_000_000})
    win.reset()
    doc.reset()
    doc.visibilityState = "visible"
    net.up = true
    const s = new WakeSocket("ws://app.test/live", {transport: FakeWS, longPollFallbackMs: 2500})
    const reconnectNow = installReconnectNow({socket: () => s, win, doc, WebSocketClass: FakeWS})
    const built = []
    const original = s.transportConnect
    s.transportConnect = function countedTransportConnect(...args) {
      built.push(this.transport === FakeWS ? "websocket" : "longpoll")
      return original.apply(this, args)
    }
    s.connect()
    await vi.advanceTimersByTimeAsync(1000)
    expect(s.isConnected()).toBe(true)

    const hidden = state.includes("hidden")
    const visibility = () => {
      doc.fire("visibilitychange") // the document first, then it bubbles to the window
      win.fire("visibilitychange")
    }
    if (hidden) {
      doc.visibilityState = "hidden"
      visibility()
    }
    if (state.startsWith("offline")) {
      net.up = false
      s.conn.die()
      await vi.advanceTimersByTimeAsync(20_000)
    } else {
      s.conn.readyState = 3
      await vi.advanceTimersByTimeAsync(hidden ? 60_000 : 2_000)
    }

    const before = built.length
    net.up = true
    doc.visibilityState = "visible"
    const wokeAt = Date.now()
    let openedAfterMs = null
    s.onOpen(() => {
      if (openedAfterMs === null) openedAfterMs = Date.now() - wokeAt
    })
    for (const event of order) {
      if (event === "visibilitychange") {
        if (hidden) visibility()
      } else if (event === "resume") doc.fire("resume")
      else win.fire("online")
    }
    await vi.advanceTimersByTimeAsync(10_000)
    const result = {
      transports: built.slice(before),
      openedAfterMs,
      connected: s.isConnected(),
      onWebSocket: s.transport === FakeWS,
    }
    reconnectNow.dispose()
    s.disconnect()
    return result
  }

  const cases = Object.keys(MEASURED).flatMap((state) => ORDERS.map((order, i) => [state, order.join(", "), i]))

  it.each(cases)("%s; %s: at most two transports, connected within 10 s, on the websocket", async (state, order, i) => {
    const r = await wake(state, order.split(", "))
    expect(r.connected).toBe(true)
    expect(r.openedAfterMs).not.toBe(null)
    expect(r.openedAfterMs).toBeLessThanOrEqual(10_000)
    expect(r.onWebSocket).toBe(true)
    expect(r.transports.length).toBeGreaterThanOrEqual(1)
    expect(r.transports.length).toBeLessThanOrEqual(MOST_PER_WAKE)
    // The record: a different number is not a fault by itself, but it must be seen.
    expect(`${state}; ${order}: ${r.transports.length}`).toBe(`${state}; ${order}: ${MEASURED[state][i]}`)
  })

  it("a reconnect of the client's own that is waiting when ours connects is dropped (why abandon() does not mark the old connection ended)", async () => {
    vi.useFakeTimers({now: 1_000_000})
    win.reset()
    doc.reset()
    doc.visibilityState = "visible"
    net.up = true
    const s = new WakeSocket("ws://app.test/live", {transport: FakeWS, longPollFallbackMs: 2500})
    const reconnectNow = installReconnectNow({socket: () => s, win, doc, WebSocketClass: FakeWS})
    let built = 0
    const original = s.transportConnect
    s.transportConnect = function countedTransportConnect(...args) {
      built += 1
      return original.apply(this, args)
    }
    s.connect()
    await vi.advanceTimersByTimeAsync(1000)
    expect(s.isConnected()).toBe(true)
    // The client's heartbeat got no answer: it closes the transport and waits
    // for the close before it schedules its own reconnect.
    const old = s.connection
    s.pendingHeartbeatRef = "unanswered"
    s.heartbeatTimeout()
    expect(s.connection).toBe(old)
    expect(s.isConnected()).toBe(false)
    // Ours comes in during that wait and drops the old connection unmarked.
    expect(reconnectNow.attempt("online")).toBe("online")
    expect(built).toBe(2)
    expect(old.ended).toBe(false)
    const ours = s.connection
    await vi.advanceTimersByTimeAsync(10_000)
    // The client's waiting reconnect saw that a connect happened meanwhile and did nothing.
    expect(built).toBe(2)
    expect(s.connection).toBe(ours)
    expect(s.isConnected()).toBe(true)
    reconnectNow.dispose()
    s.disconnect()
  })
})
