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
 *
 * Task 01a2ab9f stage 4 added `dropDead` (the drop of a conn the wake probe
 * found dead), which leans on three more internals at one place:
 * clearHeartbeats, pendingHeartbeatRef and triggerChanError. wake_probe.js
 * itself uses public Socket API only (isConnected, makeRef, push, onMessage,
 * off) and reads `conn` for identity; those are pinned at the end.
 *
 * The extension of stage 2 added the way back from LongPoll
 * (websocket_return.js, and `returnToWebSocket` / `forgetFallback` in
 * reconnect_now.js). What they lean on is pinned in the last block; how the
 * whole behaves with the real package is in websocket_return_phoenix.test.js.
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
  // the websocket-first retry
  "onOpen",
]
const SOCKET_FIELDS = [
  "closeWasClean",
  "primaryPassedHealthCheck",
  "transport",
  "reconnectTimer",
  "pendingHeartbeatRef",
  "connection",
  // forgetFallback, websocket_return.js
  "sessionStore",
  "channels",
  "encode",
  "decode",
  // websocket_return.js testAddress
  "endPoint",
  "vsn",
]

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

  it("the heartbeat timeout's teardown ends by scheduling a backoff retry and the retry tears down and connects, both only if no connect happened meanwhile (teardownAndReconnect)", () => {
    expect(String(Socket.prototype.heartbeatTimeout)).toMatch(/teardownAndReconnect\(\(\) => this\.reconnectTimer\.scheduleTimeout\(\)/)
    expect(String(socket().reconnectTimer.callback)).toMatch(/teardownAndReconnect\(\(\) => this\.connect\(\)\)/)
    const src = String(Socket.prototype.teardownAndReconnect)
    expect(src).toContain("connectClock !== this.connectClock")
    expect(src).toContain("connection.ended")
  })

  it("the client cancels a retry left from an old close by itself: its visibility handler resets the retry timer and every transportConnect clears it (why reconnect_now no longer does)", () => {
    expect(String(Socket.prototype.handleVisibilityChange)).toMatch(/this\.reconnectTimer\.reset\(\);\s*this\.teardownAndReconnect\(/)
    expect(String(Socket.prototype.transportConnect)).toContain("clearTimeout(this.reconnectTimer.timer)")
    vi.useFakeTimers()
    try {
      const built = []
      class FakeTransport {
        constructor() {
          this.readyState = 0
          built.push(this)
        }
        close() {
          this.readyState = 3
        }
      }
      const s = new Socket("ws://app.test/live", {transport: FakeTransport})
      s.connect()
      // An unclean close: the client schedules its retry, 10 ms away.
      built[0].readyState = 3
      built[0].onclose({code: 1006})
      expect(s.reconnectTimer.timer).not.toBe(null)
      let fired = 0
      const callback = s.reconnectTimer.callback
      s.reconnectTimer.callback = () => {
        fired += 1
        callback()
      }
      // Something connects inside those 10 ms, as the client's own wake handler does.
      s.connection = null
      s.transportConnect()
      expect(built).toHaveLength(2)
      vi.advanceTimersByTime(1000)
      // The leftover retry never ran, so the new transport was not torn down.
      expect(fired).toBe(0)
      expect(s.conn).toBe(built[1])
      expect(built).toHaveLength(2)
    } finally {
      vi.clearAllTimers()
      vi.useRealTimers()
    }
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
  describe("what dropDead leans on (task 01a2ab9f stage 4)", () => {
    it("`connection` can be assigned null, `conn` then reads null, and connect() starts a new transport (abandon() does this)", () => {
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
      s.connection = null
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

    it("the heartbeat timeout acts only while pendingHeartbeatRef is set, and closes whatever connection the socket has THEN (why the heartbeats are cleared before a new connection opens)", () => {
      vi.useFakeTimers()
      try {
        const closed = []
        const s = socket()
        s.transport = class {
          constructor() {
            this.readyState = 0
            this.bufferedAmount = 0
          }
          close(code) {
            closed.push(code)
            this.readyState = 3
          }
        }
        s.transportConnect()
        s.pendingHeartbeatRef = null
        s.heartbeatTimeout()
        expect(closed).toEqual([])
        s.pendingHeartbeatRef = "7"
        s.heartbeatTimeout()
        expect(closed).toEqual([1000])
        expect(s.pendingHeartbeatRef).toBe(null)
      } finally {
        vi.clearAllTimers()
        vi.useRealTimers()
      }
    })

    it("an open resets the heartbeat by itself, and clearHeartbeats now forgets the pending heartbeat too (dropDead's own `pendingHeartbeatRef = null` is a second belt)", () => {
      expect(String(Socket.prototype.onConnOpen)).toContain("this.resetHeartbeat()")
      expect(String(Socket.prototype.resetHeartbeat)).toContain("this.clearHeartbeats()")
      expect(String(Socket.prototype.clearHeartbeats)).toContain("this.pendingHeartbeatRef = null")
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
    // A socket whose transport is open and records what is sent.
    function openSocketRecording() {
      const s = socket()
      const sent = []
      s.transport = class {
        constructor() {
          this.readyState = 1
        }
        send(data) {
          sent.push(JSON.parse(data))
        }
        close() {}
      }
      s.transportConnect()
      return {s, sent}
    }

    it("push of a heartbeat frame reaches the conn when connected, with the ref from makeRef", () => {
      const {s, sent} = openSocketRecording()
      const ref = s.makeRef()
      expect(typeof ref).toBe("string")
      s.push({topic: "phoenix", event: "heartbeat", payload: {}, ref})
      expect(sent).toEqual([[null, ref, "phoenix", "heartbeat", {}]])
    })

    it("onMessage hears EVERY decoded message of the current connection, whatever its topic, and off([ref]) removes the listener", () => {
      const {s} = openSocketRecording()
      const heard = []
      const ref = s.onMessage((msg) => heard.push(msg.topic))
      s.conn.onmessage({data: JSON.stringify([null, "1", "phoenix", "phx_reply", {status: "ok"}])})
      s.conn.onmessage({data: JSON.stringify([null, null, "lv:x", "diff", {}])})
      expect(heard).toEqual(["phoenix", "lv:x"])
      s.off([ref])
      s.conn.onmessage({data: JSON.stringify([null, null, "lv:x", "diff", {}])})
      expect(heard.length).toBe(2)
    })

    it("a reply to a ref that is not the pending heartbeat's leaves Phoenix's own heartbeat alone", () => {
      const {s} = openSocketRecording()
      s.pendingHeartbeatRef = "41"
      s.conn.onmessage({data: JSON.stringify([null, "42", "phoenix", "phx_reply", {status: "ok"}])})
      expect(s.pendingHeartbeatRef).toBe("41")
      s.conn.onmessage({data: JSON.stringify([null, "41", "phoenix", "phx_reply", {status: "ok"}])})
      expect(s.pendingHeartbeatRef).toBe(null)
      s.clearHeartbeats()
    })

    it("the LongPoll transport sends no regular heartbeat (skipHeartbeat), so the probe's push is the only one there", () => {
      expect(String(LongPoll)).toContain("this.skipHeartbeat = true")
      expect(String(Socket.prototype.resetHeartbeat)).toContain("skipHeartbeat")
    })
  })

  describe("what the way back from LongPoll leans on (extension of stage 2)", () => {
    const memory = () => {
      const store = {}
      return {
        store,
        sessionStorage: {getItem: (k) => (k in store ? store[k] : null), setItem: (k, v) => (store[k] = v), removeItem: (k) => delete store[k]},
      }
    }

    it("the remembered fallback lives in `sessionStore` under phx:fallback:LongPoll, and a connect while it is there goes straight to LongPoll", () => {
      const {store, sessionStorage} = memory()
      const s = new Socket("ws://app.test/live", {longPollFallbackMs: 2500, sessionStorage, transport: class {}})
      expect(s.sessionStore).toBe(sessionStorage)
      s.storeSession("phx:fallback:LongPoll", "true")
      expect(store).toEqual({"phx:fallback:LongPoll": "true"})
      const made = []
      s.transportConnect = function () {
        made.push(this.transport)
      }
      s.connect()
      expect(made).toEqual([LongPoll])
    })

    it("with the key removed, connect tries the websocket first again", () => {
      const {sessionStorage} = memory()
      class Primary {}
      const s = new Socket("ws://app.test/live", {longPollFallbackMs: 2500, sessionStorage, transport: Primary})
      s.storeSession("phx:fallback:LongPoll", "true")
      s.sessionStore.removeItem("phx:fallback:LongPoll")
      const made = []
      s.transportConnect = function () {
        made.push(this.transport)
      }
      s.connect()
      clearTimeout(s.fallbackTimer)
      expect(made).toEqual([Primary])
    })

    it("Phoenix remembers the fallback only when the websocket never passed its health check on this page", () => {
      expect(String(Socket.prototype.connectWithFallback)).toMatch(/if \(!this\.primaryPassedHealthCheck\) \{\s*this\.storeSession\(/)
    })

    it("one failed websocket try is enough for the fallback: an error before the first open", () => {
      expect(String(Socket.prototype.connectWithFallback)).toMatch(/if \(primaryTransport && !established\) \{\s*clearTimeout\(this\.fallbackTimer\);\s*fallback\(reason\)/)
    })

    it("Phoenix's own fallback from an OPEN websocket (no answer to the first ping in time) does not report that close: no onClose, so LiveView is not told to reload", () => {
      vi.useFakeTimers()
      try {
        const built = []
        class OpenButSilent {
          constructor() {
            this.readyState = 0
            this.bufferedAmount = 0
            built.push(this)
          }
          send() {}
          close(code) {
            this.readyState = 3
            if (typeof this.onclose === "function") this.onclose({code: code || 1000})
          }
        }
        const s = new Socket("ws://app.test/live", {transport: OpenButSilent, longPollFallbackMs: 2500})
        const closes = []
        s.onClose((e) => closes.push(e && e.code))
        s.connect()
        built[0].readyState = 1
        built[0].onopen()
        vi.advanceTimersByTime(2500)
        expect(s.transport).toBe(LongPoll)
        expect(built[0].readyState).toBe(3)
        // The 1.8.5 client reported this close with code 1000, which LiveView
        // answers by reloading the page (measured on the rig).
        expect(closes).toEqual([])
      } finally {
        vi.clearAllTimers()
        vi.useRealTimers()
      }
    })

    it("replaceTransport closes the conn it finds, cancels the retry timer and the fallback timer, and sets the transport (returnToWebSocket detaches the poll first)", () => {
      const s = socket()
      let closed = 0
      s.transport = class {
        close() {
          closed += 1
        }
      }
      s.transportConnect()
      let resets = 0
      s.reconnectTimer.reset = () => (resets += 1)
      class Other {}
      s.replaceTransport(Other)
      expect(closed).toBe(1)
      expect(s.conn).toBe(null)
      expect(resets).toBe(1)
      expect(s.transport).toBe(Other)
    })

    it("the real address is `endPoint` plus the params (called each time) plus `vsn`; testAddress builds its own from `endPoint` and `vsn`", () => {
      let calls = 0
      const s = new Socket("ws://app.test/live", {
        params: () => {
          calls += 1
          return {_csrf_token: "abc"}
        },
      })
      expect(s.endPoint).toBe("ws://app.test/live/websocket")
      expect(s.vsn).toBe("2.0.0")
      const url = s.endPointURL()
      expect(calls).toBe(1)
      expect(url).toContain("ws://app.test/live/websocket")
      expect(url).toContain("_csrf_token=abc")
      expect(url).toContain("vsn=2.0.0")
    })

    it("the retry timer counts its tries in `tries`, the count sets the next delay, and replaceTransport starts it again (why the websocket-first retry puts it back)", () => {
      const s = socket()
      expect(s.reconnectTimer.tries).toBe(0)
      expect([1, 2, 3, 10].map((n) => s.reconnectAfterMs(n))).toEqual([10, 50, 100, 5000])
      expect(String(s.reconnectTimer.scheduleTimeout)).toContain("this.timerCalc(this.tries + 1)")
      s.reconnectTimer.tries = 4
      s.replaceTransport(class {})
      expect(s.reconnectTimer.tries).toBe(0)
    })

    it("a retry goes through connect(): the retry timer's callback ends in it (why wrapping connect catches every retry)", () => {
      expect(String(socket().reconnectTimer.callback)).toMatch(/\(\(\) => this\.connect\(\)\)/)
    })

    it("encode and decode turn a heartbeat into the frame the server expects and its reply back", () => {
      const s = socket()
      let frame = null
      s.encode({topic: "phoenix", event: "heartbeat", payload: {}, ref: "ws-return-1", join_ref: null}, (data) => (frame = data))
      expect(JSON.parse(frame)).toEqual([null, "ws-return-1", "phoenix", "heartbeat", {}])
      let msg = null
      s.decode(JSON.stringify([null, "ws-return-1", "phoenix", "phx_reply", {status: "ok", response: {}}]), (m) => (msg = m))
      expect(msg.ref).toBe("ws-return-1")
      expect(msg.topic).toBe("phoenix")
    })

    // A socket with an open transport that swallows what is sent.
    function openSocket() {
      const s = socket()
      s.transport = class {
        constructor() {
          this.readyState = 1
        }
        send() {}
        close() {}
      }
      s.transportConnect()
      return s
    }

    it("a push that waits for its reply shows as a `chan_reply_<ref>` binding on its channel, and the reply removes it (pushInFlight reads this)", () => {
      const s = openSocket()
      const chan = s.channel("room:1", {})
      chan.state = "joined"
      chan.joinedOnce = true
      const waiting = () => chan.bindings.filter((b) => b.event.startsWith("chan_reply_")).map((b) => b.event)
      expect(waiting()).toEqual([])
      const push = chan.push("new_message", {})
      expect(waiting()).toEqual([chan.replyEventName(push.ref)])
      expect(chan.replyEventName("7")).toBe("chan_reply_7")
      chan.trigger(chan.replyEventName(push.ref), {status: "ok", response: {}}, push.ref, chan.joinRef())
      expect(waiting()).toEqual([])
      push.cancelTimeout()
    })

    it("a push that times out removes its binding too", () => {
      const s = openSocket()
      const chan = s.channel("room:1", {})
      chan.state = "joined"
      chan.joinedOnce = true
      const push = chan.push("new_message", {}, 5)
      return new Promise((resolve) => setTimeout(resolve, 30)).then(() => {
        expect(chan.bindings.filter((b) => b.event.startsWith("chan_reply_"))).toEqual([])
        void push
      })
    })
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
  const MOST_PER_WAKE = 1
  // Transports started per wake, in the order of ORDERS below.
  const MEASURED = {
    "offline 20 s, page hidden": [1, 1, 1, 1, 1, 1],
    "offline 20 s, page visible": [1, 1, 1, 1, 1, 1],
    "transport dead without a close, hidden 60 s": [1, 1, 1, 1, 1, 1],
    "transport dead without a close, visible 2 s": [1, 1, 1, 1, 1, 1],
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
