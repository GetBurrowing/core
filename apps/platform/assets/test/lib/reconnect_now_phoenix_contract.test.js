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
