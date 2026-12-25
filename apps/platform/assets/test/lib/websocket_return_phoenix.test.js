import {describe, it, expect, beforeEach, afterEach, vi} from "vitest"

/**
 * The way back from LongPoll to the websocket (task 01a2ab9f, extension of
 * stage 2), against the REAL Phoenix package the app bundles (see
 * reconnect_now_phoenix_contract.test.js for how it is resolved).
 *
 * Real here: Phoenix's Socket, its LongPoll transport, its Channel and Push,
 * its fallback (connectWithFallback, the remembered `phx:fallback:LongPoll`),
 * reconnect_now.js and websocket_return.js, wired as app.js wires them.
 * Stand-ins, for what the browser and the server own: the window and
 * document (as in reconnect_now_phoenix_wake.test.js), the browser's
 * WebSocket, and XMLHttpRequest with a small long-poll server behind it.
 */

const env = vi.hoisted(() => {
  function target(parent) {
    const listeners = {}
    const t = {
      addEventListener(type, fn) {
        ;(listeners[type] ||= []).push(fn)
      },
      removeEventListener(type, fn) {
        listeners[type] = (listeners[type] || []).filter((f) => f !== fn)
      },
      deliver(event) {
        for (const fn of (listeners[event.type] || []).slice()) fn(event)
        if (parent) parent.deliver(event)
      },
      fire(type) {
        t.deliver({type})
      },
      reset() {
        for (const type of Object.keys(listeners)) delete listeners[type]
      },
    }
    return t
  }
  const win = target(null)
  const doc = target(win)
  doc.visibilityState = "visible"
  // Newer Phoenix clients read "hidden" from the window's document.
  win.document = doc

  // The long-poll server. The first poll of a connection (no token yet) is
  // answered 410 with a token, which is how Phoenix's LongPoll opens. Later
  // polls are held until there is a message. A POST is answered 200 and each
  // message in it gets its reply through the held poll, unless `holdReplies`.
  const server = {
    polls: 0,
    held: null,
    holdReplies: false,
    heldReplies: [],
    request(xhr) {
      setTimeout(() => {
        if (xhr.aborted) return
        // The server is down: nothing answers.
        if (server.down) return xhr.respond(null)
        if (xhr.method === "GET") {
          server.polls += 1
          if (!/token=t\b/.test(xhr.url)) return xhr.respond({status: 410, token: "t"})
          server.held = xhr
          return
        }
        xhr.respond({status: 200})
        for (const line of String(xhr.body).split("\n")) {
          const [joinRef, ref, topic] = JSON.parse(line)
          const reply = JSON.stringify([joinRef, ref, topic, "phx_reply", {status: "ok", response: {}}])
          if (server.holdReplies) server.heldReplies.push(reply)
          else server.deliver(reply)
        }
      }, 1)
    },
    deliver(message) {
      const xhr = server.held
      server.held = null
      if (xhr) xhr.respond({status: 200, token: "t", messages: [message]})
    },
    release() {
      for (const reply of server.heldReplies.splice(0)) server.deliver(reply)
    },
    // The poll breaks (the phone slept): Phoenix's LongPoll reports an error
    // and a close.
    breakPoll() {
      const xhr = server.held
      server.held = null
      if (xhr) xhr.respond(null)
    },
    reset() {
      server.down = false
      server.polls = 0
      server.held = null
      server.holdReplies = false
      server.heldReplies = []
    },
  }
  class FakeXHR {
    open(method, url) {
      this.method = method
      this.url = url
    }
    setRequestHeader() {}
    send(body) {
      this.body = body
      server.request(this)
    }
    abort() {
      this.aborted = true
    }
    respond(body) {
      if (this.aborted || this.done) return
      this.done = true
      this.readyState = 4
      this.responseText = body === null ? "" : JSON.stringify(body)
      this.onreadystatechange()
    }
  }
  win.XMLHttpRequest = FakeXHR
  globalThis.window = win
  globalThis.document = doc
  globalThis.XMLHttpRequest = FakeXHR
  return {win, doc, server}
})

import {Socket, LongPoll} from "../../../deps/phoenix"
import {installReconnectNow, PATIENT_FALLBACK_MS, WEBSOCKET_ONLY_MS} from "../../js/lib/reconnect_now.js"
import {
  createWebSocketReturn,
  pushInFlight,
  testAddress,
  WS_RETURN_TEST_MS,
  WS_RETURN_FIRST_PAUSE_MS,
  WS_RETURN_MAX_PAUSE_MS,
  WS_RETURN_VISIBLE_AFTER_MS,
  WS_RETURN_IDLE_MS,
  WS_RETURN_LOOK_AGAIN_MS,
  WS_RETURN_VISIBLE_TESTS,
  WS_RETURN_VISIBLE_END_MS,
} from "../../js/lib/websocket_return.js"

const {win, doc, server} = env

const CONNECTING = 0
const OPEN = 1
const CLOSING = 2
const CLOSED = 3
const MEMO = "phx:fallback:LongPoll"

// The browser's WebSocket, with a network behind it that `plan` describes
// per websocket made:
//   "works"    opens after `openMs`, answers heartbeats and joins
//   "blocked"  refused: an error and a close (1006) after 5 ms
//   "silent"   never opens, never fails
//   "mute"     opens, answers nothing
//   "wrongref" opens, answers a heartbeat with another ref
class FakeWebSocket {
  static made = []
  static plan = () => "works"
  static openMs = 20
  static replyMs = 10
  constructor(url) {
    this.url = url
    this.readyState = CONNECTING
    this.bufferedAmount = 0
    this.sent = []
    this.closedByPage = false
    this.kind = FakeWebSocket.plan(this, FakeWebSocket.made.length)
    FakeWebSocket.made.push(this)
    if (this.kind === "blocked") {
      setTimeout(() => {
        if (this.readyState !== CONNECTING) return
        this.readyState = CLOSED
        this.onerror({type: "error"})
        this.onclose({code: 1006})
      }, 5)
    } else if (this.kind !== "silent") {
      setTimeout(() => {
        if (this.readyState !== CONNECTING) return
        this.readyState = OPEN
        this.onopen()
      }, FakeWebSocket.openMs)
    }
  }
  send(data) {
    this.sent.push(data)
    if (this.kind === "mute") return
    const [joinRef, ref, topic] = JSON.parse(data)
    const answer = this.kind === "wrongref" ? "somebody-else" : ref
    setTimeout(() => {
      if (this.readyState === OPEN) this.onmessage({data: JSON.stringify([joinRef, answer, topic, "phx_reply", {status: "ok", response: {}}])})
    }, FakeWebSocket.replyMs)
  }
  die() {
    this.readyState = CLOSED
    this.onclose({code: 1006})
  }
  close(code) {
    this.closedByPage = true
    if (this.readyState >= CLOSING) return
    const neverOpened = this.readyState === CONNECTING
    this.readyState = CLOSING
    setTimeout(() => {
      this.readyState = CLOSED
      if (neverOpened) this.onerror({type: "error"})
      this.onclose({code: neverOpened ? 1006 : code || 1005})
    }, 1)
  }
}

const ORDERS = [
  ["visibilitychange", "resume", "online"],
  ["visibilitychange", "online", "resume"],
  ["resume", "visibilitychange", "online"],
  ["resume", "online", "visibilitychange"],
  ["online", "visibilitychange", "resume"],
  ["online", "resume", "visibilitychange"],
]

describe("back from LongPoll to the websocket, with the real Phoenix Socket, LongPoll and Channel", () => {
  let socket, store, started, results, held, busy, nav, reconnectNow, back, chan, chanErrors
  // Every transport started, with the time.
  const startedAt = []
  // When the last LongPoll connection opened.
  let longPollOpenedAt = null
  // The "websocket only" time after a drop. Off (0) except where a test is
  // about it, so the other tests show what holds once it is over.
  let webSocketOnlyMs = 0
  // reconnect_now's own isHeld (a reload held for a running upload).
  let heldForUpload = false
  // True while Phoenix's Socket itself is making a transport (not the test).
  let viaSocket = false

  const run = (ms) => vi.advanceTimersByTime(ms)
  const onLongPoll = () => socket.transport === LongPoll
  const steps = () => results.map(([what]) => what)
  const tests = () => results.filter(([what]) => what === "testing")

  // The page as app.js builds it: reconnect_now and websocket_return
  // installed before the first connect, then one channel joined.
  function build({returnOptions = {}, remembered = false} = {}) {
    store = remembered ? {[MEMO]: "true"} : {}
    socket = new Socket("ws://app.test/live", {
      transport: FakeWebSocket,
      longPollFallbackMs: 2500,
      sessionStorage: {
        getItem: (k) => (k in store ? store[k] : null),
        setItem: (k, v) => (store[k] = v),
        removeItem: (k) => delete store[k],
      },
    })
    const original = socket.transportConnect
    socket.transportConnect = function countedTransportConnect(...args) {
      started.push(this.transport === LongPoll ? "longpoll" : "ws")
      startedAt.push([started.at(-1), Date.now()])
      viaSocket = true
      try {
        return original.apply(this, args)
      } finally {
        viaSocket = false
      }
    }
    back = createWebSocketReturn({
      socket: () => socket,
      switchBack: (reason) => reconnectNow.returnToWebSocket(reason),
      forgetFallback: () => reconnectNow.forgetFallback(),
      doc,
      nav,
      WebSocketClass: FakeWebSocket,
      isHeld: () => held,
      isBusy: () => busy,
      onResult: (what, info) => results.push([what, info, Date.now()]),
      // The one try while visible is off except where a test is about it.
      visibleAfterMs: null,
      ...returnOptions,
    })
    socket.onOpen(() => {
      if (socket.transport === LongPoll) longPollOpenedAt = Date.now()
    })
    reconnectNow = installReconnectNow({
      socket: () => socket,
      win,
      doc,
      WebSocketClass: FakeWebSocket,
      isHeld: () => heldForUpload,
      webSocketOnlyMs,
      onLongPollWake: (reason) => back.wake(reason),
      onLongPollOpen: () => back.opened(),
    })
  }

  // A page that ended on LongPoll and is connected and joined there.
  //   memorized: the websocket never worked on this page, so Phoenix
  //     remembers the fallback for the session.
  //   otherwise: the websocket worked, died, and its retry was refused.
  //   loaded: the fallback was remembered from an earlier page of this
  //     session, so this page went straight to LongPoll and never made a
  //     websocket.
  function pageOnLongPoll({memorized = false, loaded = false, returnOptions} = {}) {
    build({returnOptions, remembered: loaded})
    if (loaded) {
      memorized = true
      socket.connect()
      run(100)
      expect(FakeWebSocket.made.length).toBe(0)
    } else if (memorized) {
      FakeWebSocket.plan = () => "blocked"
      socket.connect()
      run(100)
    } else {
      socket.connect()
      run(100)
      expect(socket.primaryPassedHealthCheck).toBe(true)
      FakeWebSocket.plan = () => "blocked"
      socket.conn.die()
      run(100)
    }
    expect(onLongPoll()).toBe(true)
    expect(socket.isConnected()).toBe(true)
    expect(socket.getSession(MEMO)).toBe(memorized ? "true" : null)
    chan = socket.channel("room:1", {})
    chan.onError(() => (chanErrors += 1))
    chan.join()
    run(50)
    expect(chan.isJoined()).toBe(true)
    FakeWebSocket.plan = () => "works"
    FakeWebSocket.made = []
    started.length = 0
    results.length = 0
    chanErrors = 0
  }

  function hide() {
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
  }

  function show(order = ORDERS[0]) {
    doc.visibilityState = "visible"
    for (const type of order) {
      if (type === "online") win.fire("online")
      else doc.fire(type)
    }
  }

  // Away for `awayMs`, then the wake. Time stands at the wake afterwards
  // (the look and the test have not run yet).
  function sleepThenWake(awayMs = 5000, order) {
    hide()
    run(awayMs)
    show(order)
  }

  function expectBackOnTheWebSocket() {
    expect(socket.transport).toBe(FakeWebSocket)
    expect(socket.isConnected()).toBe(true)
    expect(chan.isJoined()).toBe(true)
  }

  function expectOnTheWebSocket() {
    expect(socket.transport).toBe(FakeWebSocket)
    expect(socket.isConnected()).toBe(true)
  }

  function expectUndisturbedOnLongPoll(conn) {
    expect(onLongPoll()).toBe(true)
    expect(socket.conn).toBe(conn)
    expect(socket.isConnected()).toBe(true)
    expect(chan.isJoined()).toBe(true)
    expect(chanErrors).toBe(0)
    expect(started).toEqual([])
  }

  beforeEach(() => {
    vi.useFakeTimers()
    win.reset()
    doc.reset()
    doc.visibilityState = "visible"
    server.reset()
    FakeWebSocket.made = []
    FakeWebSocket.plan = () => "works"
    FakeWebSocket.openMs = 20
    FakeWebSocket.replyMs = 10
    started = []
    results = []
    webSocketOnlyMs = 0
    held = false
    heldForUpload = false
    busy = false
    nav = {onLine: true}
    chanErrors = 0
  })

  afterEach(() => {
    back.dispose()
    reconnectNow.dispose()
    vi.useRealTimers()
  })

  describe("the premise: without the way back, a connected LongPoll page stays there", () => {
    it("reconnect_now alone does nothing at the wake of a page connected on LongPoll (the measured 0 of 25)", () => {
      pageOnLongPoll()
      back.dispose()
      back = {wake: () => false, dispose() {}}
      const conn = socket.conn
      sleepThenWake()
      run(10000)
      expectUndisturbedOnLongPoll(conn)
    })
  })

  describe("websockets work again", () => {
    const CASES = [false, true].flatMap((memorized) => ORDERS.map((order) => [memorized ? "remembered for the session" : "not remembered", ...order]))

    it.each(CASES)("fallback %s; %s, %s, %s: the wake brings the page back to the websocket, with one test and one switch", (memo, ...order) => {
      pageOnLongPoll({memorized: memo === "remembered for the session"})
      sleepThenWake(5000, order)
      run(3000)
      expectBackOnTheWebSocket()
      expect(steps()).toEqual(["testing", "works", "switched"])
      expect(started).toEqual(["ws"])
      expect(FakeWebSocket.made.length).toBe(2) // the test, then the real one
      expect(chanErrors).toBe(1) // one rejoin
    })

    it("25 pages on LongPoll, 25 back on the websocket after the next wake", () => {
      let back25 = 0
      for (let i = 0; i < 25; i++) {
        if (i > 0) {
          back.dispose()
          reconnectNow.dispose()
          win.reset()
          doc.reset()
          server.reset()
        }
        pageOnLongPoll({memorized: i % 2 === 1})
        sleepThenWake(30000)
        run(3000)
        if (socket.transport === FakeWebSocket && socket.isConnected() && chan.isJoined()) back25 += 1
      }
      expect(back25).toBe(25)
    })

    it("the remembered fallback is cleared, so a reload of the page starts on the websocket again", () => {
      pageOnLongPoll({memorized: true})
      sleepThenWake()
      run(3000)
      expect(socket.getSession(MEMO)).toBe(null)
      expect(MEMO in store).toBe(false)
    })

    it("the test is a separate websocket to the same address: one heartbeat with a ref of its own, then closed by the page", () => {
      pageOnLongPoll()
      const conn = socket.conn
      sleepThenWake()
      run(1)
      const [probe] = FakeWebSocket.made
      expect(FakeWebSocket.made.length).toBe(1)
      expect(probe).not.toBe(socket.conn)
      expect(probe.url).toBe("ws://app.test/live/websocket?vsn=2.0.0")
      // Until its reply is in, nothing has been touched.
      run(FakeWebSocket.openMs + FakeWebSocket.replyMs - 2)
      expectUndisturbedOnLongPoll(conn)
      expect(probe.closedByPage).toBe(false)
      run(2)
      expect(probe.sent.length).toBe(1)
      const [joinRef, ref, topic, event] = JSON.parse(probe.sent[0])
      expect([joinRef, topic, event]).toEqual([null, "phoenix", "heartbeat"])
      expect(ref).toMatch(/^ws-return-/)
      expect(probe.closedByPage).toBe(true)
      expect(socket.conn).not.toBe(conn)
    })

    it("the poll is dropped without its close reaching Phoenix: no retry is scheduled and nothing but the one websocket is started", () => {
      pageOnLongPoll()
      // A close through Phoenix's handlers would reach LiveView, which reads
      // a clean close as "reload the page" (measured after a server restart).
      let closes = 0
      socket.onClose(() => (closes += 1))
      sleepThenWake()
      run(10000)
      expect(closes).toBe(0)
      expect(started).toEqual(["ws"])
      expectBackOnTheWebSocket()
    })

    it("a page that loaded on LongPoll (fallback remembered from an earlier page) comes back, and its poll's close does not reach Phoenix", () => {
      pageOnLongPoll({loaded: true})
      let closes = 0
      socket.onClose(() => (closes += 1))
      sleepThenWake()
      run(10000)
      expect(closes).toBe(0)
      expect(started).toEqual(["ws"])
      expectBackOnTheWebSocket()
      expect(socket.getSession(MEMO)).toBe(null)
    })

    it("a page whose poll broke while it slept (not connected at the wake, fallback remembered) comes back too", () => {
      pageOnLongPoll({memorized: true})
      hide()
      run(1000)
      server.breakPoll()
      run(5000)
      expect(socket.isConnected()).toBe(false)
      started.length = 0
      show()
      run(3000)
      expectBackOnTheWebSocket()
      expect(socket.getSession(MEMO)).toBe(null)
    })

    it("another look while the first test is still running starts no second test", () => {
      pageOnLongPoll()
      FakeWebSocket.openMs = 1500
      sleepThenWake()
      run(1100)
      win.fire("online") // the network came back in front: one more look
      run(100)
      expect(results.at(-1).slice(0, 2)).toEqual(["skipped", {reason: "online", why: "in_flight"}])
      expect(FakeWebSocket.made.length).toBe(1)
    })
  })

  describe("a network that blocks websockets", () => {
    it("stays on LongPoll undisturbed: same connection, channel still joined, no error, nothing started, the fallback still remembered", () => {
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      const conn = socket.conn
      const polls = server.polls
      sleepThenWake()
      run(10000)
      expectUndisturbedOnLongPoll(conn)
      expect(steps()).toEqual(["testing", "failed"])
      expect(socket.getSession(MEMO)).toBe("true")
      expect(server.polls).toBe(polls)
    })

    it.each(["silent", "mute", "wrongref"])("a websocket that is %s fails the test after WS_RETURN_TEST_MS and not before; the page is not touched", (kind) => {
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => kind
      const conn = socket.conn
      sleepThenWake()
      run(1) // the look
      const [, , t0] = tests()[0]
      run(t0 + WS_RETURN_TEST_MS - 1 - Date.now())
      expect(steps()).toEqual(["testing"])
      run(1)
      expect(steps()).toEqual(["testing", "failed"])
      expect(FakeWebSocket.made[0].closedByPage).toBe(true)
      run(10000)
      expectUndisturbedOnLongPoll(conn)
      expect(socket.getSession(MEMO)).toBe("true")
    })

    it("a websocket that opens and answers later than WS_RETURN_TEST_MS does not switch the page", () => {
      pageOnLongPoll()
      FakeWebSocket.openMs = WS_RETURN_TEST_MS
      const conn = socket.conn
      sleepThenWake()
      run(10000)
      expectUndisturbedOnLongPoll(conn)
    })

    it("WS_RETURN_TEST_MS is below the app's longPollFallbackMs (2500), so a websocket that passes is not sent back by Phoenix", () => {
      expect(WS_RETURN_TEST_MS).toBeLessThan(2500)
    })

    it("tests again only at a wake, a minute after the failure at the earliest, then after 2, 4, 8 and 15 minutes, and 15 from then on", () => {
      expect(WS_RETURN_FIRST_PAUSE_MS).toBe(60_000)
      expect(WS_RETURN_MAX_PAUSE_MS).toBe(15 * 60_000)
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      const conn = socket.conn
      // A wake every 10 s for 70 minutes.
      for (let i = 0; i < 420; i++) {
        sleepThenWake(8000)
        run(2000)
      }
      const at = tests().map(([, , t]) => t)
      const gaps = at.slice(1).map((t, i) => Math.round((t - at[i]) / 1000))
      // Each pause counts from the failure (5 ms after the test began), so
      // the first wake past it is one 10 s step later.
      expect(gaps).toEqual([70, 130, 250, 490, 910, 910, 910])
      expect(results.filter(([what]) => what === "failed").map(([, info]) => info.pause_ms / 60_000)).toEqual([1, 2, 4, 8, 15, 15, 15, 15])
      expectUndisturbedOnLongPoll(conn)
      expect(FakeWebSocket.made.length).toBe(8)
    })

    it("the pause is exact: no test 1 ms before a minute has passed since the failure, a test at the minute", () => {
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      sleepThenWake()
      run(1000)
      const [, , failedAt] = results.find(([what]) => what === "failed")
      run(failedAt + WS_RETURN_FIRST_PAUSE_MS - 1 - Date.now())
      expect(back.wake("visible")).toBe(false)
      expect(results.at(-1).slice(0, 2)).toEqual(["skipped", {reason: "visible", why: "waiting"}])
      run(1)
      expect(back.wake("visible")).toBe(true)
    })

    it("the ceiling is exact: after the fifth failure and every later one, 15 minutes and not more", () => {
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      for (let n = 1; n <= 7; n++) {
        expect(back.wake("visible")).toBe(true)
        run(10)
        const failures = results.filter(([what]) => what === "failed")
        expect(failures.length).toBe(n)
        const [, info, failedAt] = failures.at(-1)
        const pause = Math.min(60_000 * 2 ** (n - 1), 15 * 60_000)
        expect(info.pause_ms).toBe(pause)
        run(failedAt + pause - 1 - Date.now())
        expect(back.wake("visible")).toBe(false)
        run(1)
      }
    })

    it("the pauses are options: firstPauseMs 1000 and maxPauseMs 3000 give 1, 2, 3, 3 s", () => {
      pageOnLongPoll({memorized: true, returnOptions: {firstPauseMs: 1000, maxPauseMs: 3000}})
      FakeWebSocket.plan = () => "blocked"
      for (const pause of [1000, 2000, 3000, 3000]) {
        expect(back.wake("visible")).toBe(true)
        run(10)
        const [, info, failedAt] = results.filter(([what]) => what === "failed").at(-1)
        expect(info.pause_ms).toBe(pause)
        run(failedAt + pause - 1 - Date.now())
        expect(back.wake("visible")).toBe(false)
        run(1)
      }
    })

    it("no timer of its own: with no wake, nothing is tested however long the page stays open", () => {
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      sleepThenWake()
      run(3 * 60 * 60_000)
      expect(FakeWebSocket.made.length).toBe(1)
    })

    it("when the network changes and websockets work, the next allowed wake brings the page back", () => {
      pageOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      sleepThenWake()
      run(1000)
      FakeWebSocket.plan = () => "works"
      sleepThenWake(WS_RETURN_FIRST_PAUSE_MS)
      run(3000)
      expectBackOnTheWebSocket()
    })
  })

  describe("switch once", () => {
    // The test passes, but the real websocket is refused: Phoenix sends the
    // page back to LongPoll.
    const testPassesRealRefused = () => (viaSocket ? "blocked" : "works")

    it("a switch that did not hold is not repeated at the next wakes: one switch in the first minute, then the pauses grow", () => {
      pageOnLongPoll()
      FakeWebSocket.plan = testPassesRealRefused
      for (let i = 0; i < 30; i++) {
        sleepThenWake(8000)
        run(2000)
      }
      // 300 s of wakes every 10 s.
      const switches = results.filter(([what]) => what === "switched").map(([, , t]) => t)
      const gaps = switches.slice(1).map((t, i) => Math.round((t - switches[i]) / 1000))
      // Counted from the switch (a moment after its wake), so the first wake
      // past each pause is one 10 s step later.
      expect(gaps).toEqual([70, 130])
      expect(started.filter((t) => t === "ws").length).toBe(3)
      expect(results.filter(([what, info]) => what === "failed" && info.why === "fell_back").length).toBe(3)
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
    })

    it("a switch that held for more than a minute starts the pauses from the beginning", () => {
      pageOnLongPoll({memorized: true})
      // Two failed tests first: the next pause would be four minutes.
      FakeWebSocket.plan = () => "blocked"
      sleepThenWake()
      run(1000)
      sleepThenWake(WS_RETURN_FIRST_PAUSE_MS)
      run(1000)
      expect(results.filter(([what]) => what === "failed").map(([, info]) => info.pause_ms)).toEqual([60_000, 120_000])
      FakeWebSocket.plan = () => "works"
      sleepThenWake(120_000)
      run(3000)
      expectBackOnTheWebSocket()
      // Ten minutes later the server restarts: the retry is refused, the
      // page is on LongPoll again.
      run(600_000)
      FakeWebSocket.plan = () => "blocked"
      socket.conn.die()
      run(1000)
      expect(onLongPoll()).toBe(true)
      results.length = 0
      sleepThenWake()
      run(1000)
      expect(steps()).toEqual(["testing", "failed"])
      expect(results.at(-1)[1].pause_ms).toBe(60_000)
    })
  })

  describe("not during an upload, a held reload or while a message is being sent", () => {
    const GATES = [
      ["an upload is running", () => (busy = true), () => (busy = false), "upload"],
      ["a reload is held", () => (held = true), () => (held = false), "held"],
      ["the page is offline", () => (nav.onLine = false), () => (nav.onLine = true), "offline"],
    ]

    it.each(GATES)("%s at the wake: no test, the page is not touched, and the next wake tests at once", (_name, set, clear, why) => {
      pageOnLongPoll()
      const conn = socket.conn
      set()
      sleepThenWake()
      run(3000)
      expect(FakeWebSocket.made.length).toBe(0)
      expect(results.at(-1)[1].why).toBe(why)
      expectUndisturbedOnLongPoll(conn)
      clear()
      sleepThenWake()
      run(3000)
      expectBackOnTheWebSocket()
    })

    it.each(GATES)("%s by the time the test has passed: no switch, not counted as a failure, the next wake tests at once", (_name, set, clear, why) => {
      pageOnLongPoll({memorized: true})
      const conn = socket.conn
      sleepThenWake()
      run(5)
      set()
      run(3000)
      expect(steps()).toEqual(["testing", "works", "not_switched"])
      expect(results.at(-1)[1].why).toBe(why)
      expectUndisturbedOnLongPoll(conn)
      // The test passed, so the fallback is no longer remembered.
      expect(socket.getSession(MEMO)).toBe(null)
      clear()
      sleepThenWake()
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("a push that still waits for its reply at the wake: no test; after the reply the next wake switches", () => {
      pageOnLongPoll()
      const conn = socket.conn
      server.holdReplies = true
      let replied = 0
      chan.push("new_message", {body: "hello"}).receive("ok", () => (replied += 1))
      run(50)
      expect(pushInFlight(socket)).toBe(true)
      sleepThenWake()
      run(3000)
      expect(FakeWebSocket.made.length).toBe(0)
      expect(results.at(-1)[1].why).toBe("sending")
      expectUndisturbedOnLongPoll(conn)
      server.release()
      run(50)
      expect(replied).toBe(1)
      expect(pushInFlight(socket)).toBe(false)
      sleepThenWake()
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("a push sent while the test runs: no switch, the reply still arrives on the poll, exactly once", () => {
      pageOnLongPoll()
      const conn = socket.conn
      server.holdReplies = true
      let replied = 0
      sleepThenWake()
      run(5)
      chan.push("new_message", {body: "hello"}).receive("ok", () => (replied += 1))
      run(3000)
      expect(steps()).toEqual(["testing", "works", "not_switched"])
      expect(results.at(-1)[1].why).toBe("sending")
      expectUndisturbedOnLongPoll(conn)
      server.release()
      run(50)
      expect(replied).toBe(1)
    })

    it("a joined channel with nothing on its way is not `sending`", () => {
      pageOnLongPoll()
      expect(pushInFlight(socket)).toBe(false)
    })
  })

  describe("only at a wake or when the page becomes visible", () => {
    it("asked while the page is hidden: nothing", () => {
      pageOnLongPoll()
      hide()
      expect(back.wake("visible")).toBe(false)
      expect(FakeWebSocket.made.length).toBe(0)
      expect(results.at(-1).slice(0, 2)).toEqual(["skipped", {reason: "visible", why: "hidden"}])
    })

    it("`resume` and `online` while hidden start no test", () => {
      pageOnLongPoll()
      hide()
      doc.fire("resume")
      win.fire("online")
      run(5000)
      expect(FakeWebSocket.made.length).toBe(0)
    })

    it("the page goes to the background while the test runs: cancelled, the test socket closed, no switch even when its reply comes, not a failure", () => {
      pageOnLongPoll()
      FakeWebSocket.plan = () => "silent"
      const conn = socket.conn
      sleepThenWake()
      run(100)
      const [probe] = FakeWebSocket.made
      hide()
      expect(steps()).toEqual(["testing", "cancelled"])
      expect(probe.closedByPage).toBe(true)
      expect(back.inFlight()).toBe(false)
      // The timer of the cancelled test fires late, as timers do after a
      // sleep: it must not count.
      run(WS_RETURN_TEST_MS + 5000)
      expect(steps()).toEqual(["testing", "cancelled"])
      expectUndisturbedOnLongPoll(conn)
      // The next wake tests at once: no pause was started.
      FakeWebSocket.plan = () => "works"
      show()
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("returnToWebSocket itself refuses while the page is hidden", () => {
      pageOnLongPoll()
      const conn = socket.conn
      hide()
      expect(reconnectNow.returnToWebSocket("visible")).toBe(false)
      expectUndisturbedOnLongPoll(conn)
    })
  })

  describe("returnToWebSocket (reconnect_now.js)", () => {
    it("does nothing on a page that is on the websocket", () => {
      build()
      socket.connect()
      run(100)
      const conn = socket.conn
      started.length = 0
      expect(reconnectNow.returnToWebSocket("visible")).toBe(false)
      expect(socket.conn).toBe(conn)
      expect(started).toEqual([])
    })

    it("does nothing after a deliberate disconnect: it stays down", () => {
      pageOnLongPoll()
      socket.disconnect()
      run(2000)
      started.length = 0
      expect(reconnectNow.returnToWebSocket("visible")).toBe(false)
      run(5000)
      expect(started).toEqual([])
      expect(socket.isConnected()).toBe(false)
    })

    it("does nothing while reconnect_now's own isHeld says a reload is held for an upload", () => {
      pageOnLongPoll()
      const conn = socket.conn
      heldForUpload = true
      expect(reconnectNow.returnToWebSocket("visible")).toBe(false)
      expectUndisturbedOnLongPoll(conn)
    })

    it("the test passed but the page is no longer on LongPoll when its reply comes: nothing more is started", () => {
      pageOnLongPoll()
      FakeWebSocket.openMs = 500
      sleepThenWake()
      run(100)
      // Something else brought the websocket back meanwhile.
      reconnectNow.returnToWebSocket("visible")
      run(300)
      expect(started).toEqual(["ws"])
      run(3000)
      expect(started).toEqual(["ws"])
      expect(steps()).toEqual(["testing", "works", "refused"])
      expectBackOnTheWebSocket()
    })

    it("does not clear the remembered fallback by itself: only a test that passed does", () => {
      pageOnLongPoll({memorized: true})
      reconnectNow.returnToWebSocket("visible")
      run(3000)
      expect(socket.getSession(MEMO)).toBe("true")
      // Phoenix goes straight back to LongPoll while it is remembered.
      expect(onLongPoll()).toBe(true)
    })

    it("forgetFallback removes exactly Phoenix's key", () => {
      pageOnLongPoll({memorized: true})
      store.other = "kept"
      reconnectNow.forgetFallback()
      expect(store).toEqual({other: "kept"})
    })
  })

  describe("the test's address", () => {
    // A connection counter will add `pc_mark`, `pc_n` and `pc_shell` to the
    // real connection's parameters; the server counts lines that carry a mark.
    function socketWithParams(endPoint = "ws://app.test/live") {
      let calls = 0
      const s = new Socket(endPoint, {
        transport: FakeWebSocket,
        params: () => {
          calls += 1
          return {_csrf_token: "abc", timezone: "Europe/Berlin", pc_mark: "m1", pc_n: calls, pc_shell: "app"}
        },
      })
      return {s, calls: () => calls}
    }

    it("carries no `pc_` key, and nothing else from the socket's params, although the real address carries them all", () => {
      const {s} = socketWithParams()
      expect(s.endPointURL()).toMatch(/pc_mark=m1/)
      expect(s.endPointURL()).toMatch(/pc_n=/)
      expect(s.endPointURL()).toMatch(/pc_shell=app/)
      const url = new URL(testAddress(s))
      expect([...url.searchParams.keys()]).toEqual(["vsn"])
      expect(testAddress(s)).not.toMatch(/pc_/)
      expect(testAddress(s)).toBe("ws://app.test/live/websocket?vsn=2.0.0")
    })

    it("does not call the socket's params function (a counter in it is not advanced by a test)", () => {
      const {s, calls} = socketWithParams()
      testAddress(s)
      testAddress(s)
      expect(calls()).toBe(0)
    })

    it("a whole test, from the wake to the switch, sends no `pc_` key on the test socket", () => {
      pageOnLongPoll()
      socket.params = () => ({_csrf_token: "abc", pc_mark: "m1", pc_n: 7, pc_shell: "app"})
      sleepThenWake()
      run(3000)
      const [probe, real] = FakeWebSocket.made
      expect(probe.url).toBe("ws://app.test/live/websocket?vsn=2.0.0")
      expect(real.url).toMatch(/pc_mark=m1/)
      expectBackOnTheWebSocket()
    })

    it.each([
      ["/live", "https://app.test/chat/general?x=1", "wss://app.test/live/websocket?vsn=2.0.0"],
      ["/live", "http://localhost:4000/inbox", "ws://localhost:4000/live/websocket?vsn=2.0.0"],
      ["//other.test/live", "https://app.test/", "wss://other.test/live/websocket?vsn=2.0.0"],
      ["wss://app.test/live", "https://elsewhere.test/", "wss://app.test/live/websocket?vsn=2.0.0"],
    ])("endpoint %s on a page at %s gives %s", (endPoint, page, expected) => {
      const {s} = socketWithParams(endPoint)
      expect(testAddress(s, page)).toBe(expected)
    })
  })

  describe("the server restarts under a page whose websocket had worked (do not fall off)", () => {
    let longPollOpens

    // The page is on the websocket and joined; the health check has passed.
    function pageOnTheWebSocket() {
      build()
      socket.connect()
      run(100)
      expect(socket.primaryPassedHealthCheck).toBe(true)
      chan = socket.channel("room:1", {})
      chan.onError(() => (chanErrors += 1))
      chan.join()
      run(50)
      expect(chan.isJoined()).toBe(true)
      longPollOpens = 0
      socket.onOpen(() => {
        if (socket.transport === LongPoll) longPollOpens += 1
      })
      started.length = 0
      startedAt.length = 0
      results.length = 0
    }

    // The server goes down: the websocket is closed with 1012, and from then
    // on websockets are refused and polls are not answered.
    function serverGoesDown() {
      FakeWebSocket.plan = () => "blocked"
      server.down = true
      const conn = socket.conn
      conn.readyState = CLOSED
      conn.onclose({code: 1012})
    }

    function serverComesBack() {
      FakeWebSocket.plan = () => "works"
      server.down = false
    }

    it("every retry starts with the websocket and tries LongPoll right after; when the server is back the page is on the websocket, and LongPoll never opened", () => {
      pageOnTheWebSocket()
      serverGoesDown()
      run(30_000)
      expect(started.length).toBeGreaterThan(10)
      // ws, longpoll, ws, longpoll, ...
      expect(started.filter((_t, i) => i % 2 === 0).every((t) => t === "ws")).toBe(true)
      expect(started.filter((_t, i) => i % 2 === 1).every((t) => t === "longpoll")).toBe(true)
      expect(socket.isConnected()).toBe(false)
      serverComesBack()
      run(6000)
      expect(longPollOpens).toBe(0)
      expectBackOnTheWebSocket()
      expect(steps()).toEqual([]) // no test was needed
    })

    it("Phoenix's backoff is kept: after the first two retries (10 ms each) they come 50, 100, 150, 200, 250, 500, 1000, 2000 ms apart and then every 5 s", () => {
      pageOnTheWebSocket()
      serverGoesDown()
      const t0 = Date.now()
      run(30_000)
      const ws = startedAt.filter(([t]) => t === "ws").map(([, at]) => at - t0)
      const gaps = ws.slice(1).map((at, i) => at - ws[i])
      // Each retry lasts the 5 ms a refused websocket takes here, then the
      // backoff step. The first retry is Phoenix's own (the page was still on
      // the websocket), and its fallback starts the count again once.
      const steps = [10, 50, 100, 150, 200, 250, 500, 1000, 2000, 5000]
      expect(ws[0]).toBe(10)
      // What one failed retry takes on top of its step: a few ms, the same
      // for every retry (8 with the 1.8.5 client, 7 with 1.8.19: the next
      // retry is scheduled when the poll fails, not when the websocket did).
      const extra = gaps[0] - steps[0]
      expect(extra).toBeGreaterThanOrEqual(5)
      expect(extra).toBeLessThanOrEqual(8)
      expect(gaps.slice(0, 10)).toEqual(steps.map((ms) => ms + extra))
      expect(gaps.slice(10).every((ms) => ms === 5000 + extra)).toBe(true)
      expect(ws.length).toBeLessThanOrEqual(16)
    })

    it("the same again at the next restart, and after a return from LongPoll", () => {
      pageOnTheWebSocket()
      serverGoesDown()
      run(10_000)
      serverComesBack()
      run(6000)
      expectBackOnTheWebSocket()
      // A network that blocks websockets for a while: the page ends on
      // LongPoll, and the way back returns it at a wake.
      FakeWebSocket.plan = () => "blocked"
      socket.conn.die()
      run(1000)
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
      FakeWebSocket.plan = () => "works"
      sleepThenWake()
      run(3000)
      expectBackOnTheWebSocket()
      // The next restart: LongPoll has not opened since this websocket did.
      started.length = 0
      longPollOpens = 0
      serverGoesDown()
      run(10_000)
      expect(started.filter((_t, i) => i % 2 === 0).every((t) => t === "ws")).toBe(true)
      serverComesBack()
      run(6000)
      expect(longPollOpens).toBe(0)
      expectBackOnTheWebSocket()
    })

    it("a network that blocks websockets still ends on LongPoll at the first fallback, and no further websocket is tried once the poll has opened", () => {
      pageOnTheWebSocket()
      FakeWebSocket.plan = () => "blocked"
      socket.conn.die()
      run(1000)
      expect(started).toEqual(["ws", "longpoll"])
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
      // The poll breaks later, in front: it is retried, on LongPoll.
      server.breakPoll()
      run(10_000)
      expect(started).toEqual(["ws", "longpoll", "longpoll"])
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
    })

    it("a page whose websocket never worked is left to Phoenix: after the first fallback its retries stay on LongPoll", () => {
      build()
      FakeWebSocket.plan = () => "blocked"
      server.down = true
      socket.connect()
      run(10_000)
      expect(socket.primaryPassedHealthCheck).toBe(false)
      expect(started[0]).toBe("ws")
      expect(started.slice(1).every((t) => t === "longpoll")).toBe(true)
      expect(started.length).toBeGreaterThan(3)
    })

    it("connect() while a connection is being made starts nothing and closes nothing", () => {
      pageOnTheWebSocket()
      serverGoesDown()
      run(16)
      // The first retry has fallen back: a poll is being made.
      expect(started).toEqual(["ws", "longpoll"])
      const conn = socket.conn
      expect(conn).toBeInstanceOf(LongPoll)
      socket.connect()
      expect(socket.conn).toBe(conn)
      expect(started).toEqual(["ws", "longpoll"])
    })

    it("the dying server still answers one poll, so LongPoll opens and then breaks: the retries go on, and the page is connected again when the server is back", () => {
      pageOnTheWebSocket()
      // Websockets are refused already, polls are still answered.
      FakeWebSocket.plan = () => "blocked"
      const conn = socket.conn
      conn.readyState = CLOSED
      conn.onclose({code: 1012})
      run(100)
      expect(longPollOpens).toBe(1)
      expect(socket.isConnected()).toBe(true)
      // Now the server is gone: the poll breaks.
      server.down = true
      server.breakPoll()
      run(100)
      expect(socket.isConnected()).toBe(false)
      const before = started.length
      run(20_000)
      // With the 1.8.5 client nothing retried here: the close handler of a
      // poll made right after a failed websocket is switched off by that
      // websocket's own late close.
      expect(started.length).toBeGreaterThan(before + 5)
      serverComesBack()
      run(6000)
      expect(socket.isConnected()).toBe(true)
      expect(chan.isJoined()).toBe(true)
    })

    it("an error that leaves the poll open (a send that timed out) starts no retry: the connection is not torn down", () => {
      pageOnLongPoll()
      const conn = socket.conn
      conn.onerror("timeout")
      run(10_000)
      expect(socket.conn).toBe(conn)
      expect(socket.isConnected()).toBe(true)
      expect(started).toEqual([])
    })

    it("a poll that breaks in the same moment as a deliberate disconnect is not retried: it stays down", () => {
      pageOnLongPoll()
      server.breakPoll()
      socket.disconnect()
      run(10_000)
      expect(started).toEqual([])
      expect(socket.isConnected()).toBe(false)
    })

    describe("more patience once a websocket has worked: 10 s before the fallback instead of 2.5 s", () => {
      let thresholds

      // What Phoenix is given as the fallback threshold at each connect.
      function watchThresholds() {
        thresholds = []
        const original = socket.connectWithFallback
        socket.connectWithFallback = function watched(transport, ms) {
          thresholds.push(ms)
          return original.call(this, transport, ms)
        }
      }

      it("the constant is 10,000", () => {
        expect(PATIENT_FALLBACK_MS).toBe(10_000)
      })

      it("a page that does not know yet whether websockets work connects with 2,500; once its websocket has passed the health check, with 10,000", () => {
        build()
        watchThresholds()
        socket.connect()
        expect(thresholds).toEqual([2500])
        run(100)
        expect(socket.primaryPassedHealthCheck).toBe(true)
        socket.conn.die()
        run(100)
        expect(thresholds).toEqual([2500, 10_000])
        expectOnTheWebSocket()
      })

      it("a just-started server answers the first ping after 5 s: the page stays on the websocket, no poll is started and nothing is closed", () => {
        pageOnTheWebSocket()
        let closes = 0
        socket.onClose(() => (closes += 1))
        socket.conn.die()
        closes = 0
        FakeWebSocket.replyMs = 5000
        run(9000)
        expect(started).toEqual(["ws"])
        expect(closes).toBe(0)
        expectOnTheWebSocket()
        expect(longPollOpens).toBe(0)
      })

      it("the same slow ping on a page whose websocket never worked falls back after 2.5 s, as before", () => {
        build()
        FakeWebSocket.replyMs = 5000
        socket.connect()
        run(FakeWebSocket.openMs + 2499)
        expect(started).toEqual(["ws"])
        run(1)
        expect(started).toEqual(["ws", "longpoll"])
      })

      it("the patience has an end: no answer for 10 s after the open, and Phoenix falls back", () => {
        pageOnTheWebSocket()
        socket.conn.die()
        FakeWebSocket.replyMs = 60_000
        run(10) // Phoenix's retry
        run(FakeWebSocket.openMs + 9999)
        expect(started).toEqual(["ws"])
        run(1)
        expect(started).toEqual(["ws", "longpoll"])
      })

      it("an open refusal still falls back at once", () => {
        pageOnTheWebSocket()
        FakeWebSocket.plan = () => "blocked"
        socket.conn.die()
        run(20)
        expect(started).toEqual(["ws", "longpoll"])
      })

      it("it does not stick: a page on LongPoll whose websocket never passed returns with 2,500, and the value follows the health check at every connect", () => {
        pageOnLongPoll({memorized: true})
        watchThresholds()
        sleepThenWake()
        run(10)
        run(FakeWebSocket.openMs + FakeWebSocket.replyMs)
        expect(thresholds).toEqual([2500])
        run(3000)
        expectBackOnTheWebSocket()
        expect(socket.primaryPassedHealthCheck).toBe(true)
        socket.conn.die()
        run(100)
        expect(thresholds).toEqual([2500, 10_000])
        // Not a state Phoenix reaches by itself; it shows the value is read
        // from the health check each time and not left on the socket.
        socket.primaryPassedHealthCheck = false
        socket.conn.die()
        run(100)
        expect(thresholds).toEqual([2500, 10_000, 2500])
      })

      it("a socket set up without a fallback gets none", () => {
        socket = new Socket("ws://app.test/live", {transport: FakeWebSocket})
        reconnectNow = installReconnectNow({socket: () => socket, win, doc, WebSocketClass: FakeWebSocket})
        back = {dispose() {}}
        socket.connect()
        run(100)
        socket.conn.die()
        run(100)
        expect(socket.longPollFallbackMs).toBe(undefined)
        expect(socket.isConnected()).toBe(true)
      })
    })

    it("a hidden page does not retry at all (Phoenix's rule); the wake makes one websocket try", () => {
      pageOnTheWebSocket()
      hide()
      serverGoesDown()
      run(30_000)
      expect(started).toEqual([])
      serverComesBack()
      show()
      run(3000)
      expect(started).toEqual(["ws"])
      expectBackOnTheWebSocket()
    })
  })

  describe("right after a drop, a page whose websocket has worked uses only the websocket for 15 s", () => {
    let longPollOpens, dropAt

    function pageOnTheWebSocket(options = {}) {
      webSocketOnlyMs = WEBSOCKET_ONLY_MS
      build(options)
      socket.connect()
      run(100)
      expect(socket.primaryPassedHealthCheck).toBe(true)
      chan = socket.channel("room:1", {})
      chan.onError(() => (chanErrors += 1))
      chan.join()
      run(50)
      longPollOpens = 0
      socket.onOpen(() => {
        if (socket.transport === LongPoll) longPollOpens += 1
      })
      started.length = 0
      startedAt.length = 0
      results.length = 0
    }

    // The websocket is closed by the other side; from then on websockets
    // are refused. `pollsAnswered`: the dying server still answers polls.
    function drop({code = 1012, pollsAnswered = false} = {}) {
      FakeWebSocket.plan = () => "blocked"
      server.down = !pollsAnswered
      const conn = socket.conn
      conn.readyState = CLOSED
      dropAt = Date.now()
      conn.onclose({code})
    }
    const sinceDrop = (ms) => run(dropAt + ms - Date.now())
    const firstLongPollAt = () => {
      const first = startedAt.find(([t]) => t === "longpoll")
      return first ? first[1] - dropAt : null
    }

    it("the constant is 15,000", () => {
      expect(WEBSOCKET_ONLY_MS).toBe(15_000)
    })

    it.each([1012, 1006, 1001, 1011])("closed with %i: for 15 s every retry goes to the websocket only, with Phoenix's own pauses, and no poll is started", (code) => {
      pageOnTheWebSocket()
      drop({code})
      sinceDrop(14_999)
      expect(started.length).toBeGreaterThan(8)
      expect(started.every((t) => t === "ws")).toBe(true)
      const at = startedAt.map(([, t]) => t - dropAt)
      const gaps = at.slice(1).map((t, i) => t - at[i])
      // Each refused websocket takes 5 ms here; then Phoenix's step.
      expect(at[0]).toBe(10)
      expect(gaps.slice(0, 9)).toEqual([50, 100, 150, 200, 250, 500, 1000, 2000, 5000].map((ms) => ms + 5))
    })

    it("the dying server goes on answering polls for the whole 15 s: LongPoll does not open, so it cannot catch the page", () => {
      pageOnTheWebSocket()
      drop({pollsAnswered: true})
      sinceDrop(14_999)
      expect(longPollOpens).toBe(0)
      expect(server.polls).toBe(0)
    })

    it("after the 15 s it is as before: the next retry starts with the websocket and tries LongPoll if that fails", () => {
      pageOnTheWebSocket()
      drop({pollsAnswered: true})
      sinceDrop(14_999)
      expect(firstLongPollAt()).toBe(null)
      sinceDrop(25_000)
      // The first retry past the 15 s (they are 5 s apart by then).
      expect(firstLongPollAt()).toBeGreaterThanOrEqual(15_000)
      expect(firstLongPollAt()).toBeLessThan(20_100)
      const i = started.indexOf("longpoll")
      expect(started[i - 1]).toBe("ws")
      // A network that blocks websockets: the poll opens there, up to 15 s
      // (and one pause) later than before.
      expect(longPollOpens).toBe(1)
      expect(socket.isConnected()).toBe(true)
    })

    it("the server is back inside the 15 s: the next retry opens the websocket; no fallback is armed, so a slow first ping changes nothing", () => {
      pageOnTheWebSocket()
      drop()
      sinceDrop(8000)
      FakeWebSocket.plan = () => "works"
      FakeWebSocket.replyMs = 60_000
      server.down = false
      sinceDrop(45_000)
      expect(started.every((t) => t === "ws")).toBe(true)
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
      expect(longPollOpens).toBe(0)
    })

    it("the fallback timer of the attempt before is stopped: a websocket that broke before its first ping came back does not send the page to LongPoll 10 s later", () => {
      pageOnTheWebSocket()
      // A long outage first, so that the reconnect is made with the fallback armed.
      drop()
      sinceDrop(16_000)
      FakeWebSocket.plan = () => "works"
      FakeWebSocket.replyMs = 60_000 // the first ping is not answered
      server.down = false
      sinceDrop(22_000)
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
      started.length = 0
      startedAt.length = 0
      // It breaks again one second later, ping still unanswered; polls would be answered.
      run(1000)
      drop({pollsAnswered: true})
      sinceDrop(14_999)
      expect(started.every((t) => t === "ws")).toBe(true)
      expect(longPollOpens).toBe(0)
    })

    it("only the close of a websocket that was OPEN starts the 15 s: the refused retries inside them do not start them again", () => {
      pageOnTheWebSocket()
      drop()
      sinceDrop(40_000)
      expect(firstLongPollAt()).toBeLessThan(20_100)
    })

    it("a page whose websocket never passed its health check is untouched: a refused retry falls back at once", () => {
      webSocketOnlyMs = WEBSOCKET_ONLY_MS
      build()
      FakeWebSocket.plan = () => "mute" // opens, the first ping is never answered
      socket.connect()
      run(500)
      expect(socket.isConnected()).toBe(true)
      expect(socket.primaryPassedHealthCheck).toBe(false)
      started.length = 0
      FakeWebSocket.plan = () => "blocked"
      socket.conn.readyState = CLOSED
      socket.conn.onclose({code: 1012})
      run(100)
      expect(started).toEqual(["ws", "longpoll"])
    })

    it("a disconnect by the page itself does not start the 15 s: the next connect is made with the fallback, as before", () => {
      pageOnTheWebSocket()
      socket.disconnect()
      run(2000)
      FakeWebSocket.plan = () => "blocked"
      started.length = 0
      socket.connect()
      run(100)
      expect(started).toEqual(["ws", "longpoll"])
    })

    it("leaving the page and coming back (pagehide, pageshow: Phoenix disconnects and connects itself) does not start them either", () => {
      pageOnTheWebSocket()
      win.fire("pagehide")
      run(2000)
      FakeWebSocket.plan = () => "blocked"
      started.length = 0
      win.fire("pageshow")
      run(100)
      expect(started).toEqual(["ws", "longpoll"])
    })

    it("a network that swallows websockets without a word: the try still being made when the 15 s end is given up, and the next one falls back after its 10 s", () => {
      pageOnTheWebSocket()
      FakeWebSocket.plan = () => "silent"
      const conn = socket.conn
      conn.readyState = CLOSED
      dropAt = Date.now()
      conn.onclose({code: 1006})
      sinceDrop(14_999)
      expect(started).toEqual(["ws"])
      // Phoenix's retry: its pause, then its teardown of the hanging try.
      sinceDrop(15_500)
      expect(started).toEqual(["ws", "ws"])
      const second = startedAt[1][1]
      run(second + PATIENT_FALLBACK_MS - 1 - Date.now())
      expect(started).toEqual(["ws", "ws"])
      run(1)
      expect(started).toEqual(["ws", "ws", "longpoll"])
      run(100)
      expect(socket.isConnected()).toBe(true)
    })

    it("a websocket that was started just before the 15 s ended is left to open", () => {
      pageOnTheWebSocket()
      drop()
      sinceDrop(12_000)
      // The server is back but slow to accept: the retry at about 14.3 s opens at 15.8 s.
      FakeWebSocket.plan = () => "works"
      FakeWebSocket.openMs = 1500
      server.down = false
      sinceDrop(14_999)
      const n = started.length
      const conn = socket.conn
      expect(socket.connectionState()).toBe("connecting")
      sinceDrop(20_000)
      expect(started.length).toBe(n)
      expect(socket.conn).toBe(conn)
      expect(socket.isConnected()).toBe(true)
    })

    it("with the try while visible: where websockets are blocked for 20 s and then work, the page is on LongPoll after the 15 s and back on the websocket 3 to 8 s after the poll opened", () => {
      pageOnTheWebSocket({returnOptions: {visibleAfterMs: WS_RETURN_VISIBLE_AFTER_MS, random: () => 0}})
      drop({pollsAnswered: true})
      sinceDrop(20_000)
      expect(longPollOpens).toBe(1)
      FakeWebSocket.plan = () => "works"
      run(longPollOpenedAt + 2999 - Date.now())
      expect(onLongPoll()).toBe(true)
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("a poll that breaks after the 15 s is still retried", () => {
      pageOnTheWebSocket()
      drop({pollsAnswered: true})
      sinceDrop(21_000)
      expect(socket.isConnected()).toBe(true)
      const before = started.length
      server.breakPoll()
      run(5000)
      expect(started.length).toBeGreaterThan(before)
      expect(socket.isConnected()).toBe(true)
    })
  })

  describe("one try while visible, 3 to 8 s after LongPoll has opened", () => {
    let rnd

    // On LongPoll, visible, nobody wakes the page; websockets work again.
    function leftOnLongPoll(options = {}) {
      pageOnLongPoll({...options, returnOptions: {visibleAfterMs: WS_RETURN_VISIBLE_AFTER_MS, random: () => rnd, ...(options.returnOptions || {})}})
    }
    const sinceOpen = (ms) => run(longPollOpenedAt + ms - Date.now())

    beforeEach(() => {
      rnd = 0
    })

    it("the constants: 3 to 8 seconds, and 60 seconds without input", () => {
      expect(WS_RETURN_VISIBLE_AFTER_MS).toEqual([3000, 8000])
      expect(WS_RETURN_IDLE_MS).toBe(60_000)
    })

    it.each([
      [0, 3000],
      [0.5, 5500],
      [0.998, 7990],
    ])("random %f: nothing until %i ms after the poll opened, then one test and the page is back on the websocket, with no wake", (r, ms) => {
      rnd = r
      leftOnLongPoll()
      const conn = socket.conn
      sinceOpen(ms - 1)
      expect(FakeWebSocket.made.length).toBe(0)
      expectUndisturbedOnLongPoll(conn)
      run(1)
      expect(steps()).toEqual(["testing"])
      expect(results[0][1].reason).toBe("visible_page")
      run(3000)
      expect(steps()).toEqual(["testing", "works", "switched"])
      expectBackOnTheWebSocket()
    })

    it("off unless asked for: with visibleAfterMs null nothing is tested without a wake", () => {
      pageOnLongPoll()
      run(60_000)
      expect(FakeWebSocket.made.length).toBe(0)
    })

    it.each(["keydown", "pointerdown", "touchstart"])("the person has used the page since the poll opened (%s): no test until 60 s have passed without input", (type) => {
      leftOnLongPoll()
      const conn = socket.conn
      sinceOpen(1000)
      doc.fire(type)
      const inputAt = Date.now()
      sinceOpen(3000)
      expect(FakeWebSocket.made.length).toBe(0)
      run(inputAt + WS_RETURN_IDLE_MS - 1 - Date.now())
      expect(FakeWebSocket.made.length).toBe(0)
      expectUndisturbedOnLongPoll(conn)
      run(1)
      expect(steps()).toEqual(["testing"])
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("more input while waiting moves the test on: always 60 s after the last one", () => {
      leftOnLongPoll()
      sinceOpen(1000)
      doc.fire("keydown")
      run(30_000)
      doc.fire("pointerdown")
      const lastAt = Date.now()
      run(40_000) // 70 s after the first input, 40 s after the last
      expect(FakeWebSocket.made.length).toBe(0)
      run(lastAt + WS_RETURN_IDLE_MS - 1 - Date.now())
      expect(FakeWebSocket.made.length).toBe(0)
      run(1)
      expect(steps()).toEqual(["testing"])
    })

    it("input from BEFORE the poll opened does not delay it", () => {
      leftOnLongPoll()
      hide() // drops the try of the first opening
      doc.visibilityState = "visible"
      doc.fire("keydown")
      run(1000)
      back.opened() // a poll opens now
      const openedAt = Date.now()
      run(2999)
      expect(FakeWebSocket.made.length).toBe(0)
      run(1)
      expect(steps()).toEqual(["testing"])
      expect(Date.now() - openedAt).toBe(3000)
    })

    it("input while the test runs: no switch, and the test comes again 60 s after that input", () => {
      leftOnLongPoll()
      FakeWebSocket.openMs = 500
      const conn = socket.conn
      sinceOpen(3100)
      doc.fire("keydown")
      const inputAt = Date.now()
      run(2000)
      expect(steps()).toEqual(["testing", "works", "not_switched"])
      expect(results.at(-1)[1].why).toBe("input")
      expectUndisturbedOnLongPoll(conn)
      run(inputAt + WS_RETURN_IDLE_MS - 1 - Date.now())
      expect(tests().length).toBe(1)
      run(1)
      expect(tests().length).toBe(2)
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("a wake's test is not held back by input: the wake is the moment", () => {
      leftOnLongPoll()
      doc.fire("keydown")
      sleepThenWake(1000)
      doc.fire("keydown")
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("the constants: look again after 5 s, three tests at most, the end after 5 minutes", () => {
      expect(WS_RETURN_LOOK_AGAIN_MS).toBe(5000)
      expect(WS_RETURN_VISIBLE_TESTS).toBe(3)
      expect(WS_RETURN_VISIBLE_END_MS).toBe(5 * 60_000)
    })

    it("where websockets are blocked: three tests, each at the end of the pause after the one before (1 minute, 2 minutes), and then quiet without a wake", () => {
      leftOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      const conn = socket.conn
      run(3 * 60 * 60_000)
      expect(steps()).toEqual(["testing", "failed", "testing", "failed", "testing", "failed"])
      const at = tests().map(([, , t]) => t)
      // A refused test fails 5 ms after it began; the pause counts from there.
      expect(at[1] - at[0]).toBe(60_000 + 5)
      expect(at[2] - at[1]).toBe(120_000 + 5)
      expect(FakeWebSocket.made.length).toBe(3)
      expectUndisturbedOnLongPoll(conn)
    })

    it("a failed first test, and websockets work a minute later: the second test brings the page back by itself", () => {
      leftOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      sinceOpen(3100)
      expect(steps()).toEqual(["testing", "failed"])
      FakeWebSocket.plan = () => "works"
      run(WS_RETURN_FIRST_PAUSE_MS)
      run(3000)
      expect(steps()).toEqual(["testing", "failed", "testing", "works", "switched"])
      expectBackOnTheWebSocket()
      // The chain is over: nothing more is tested.
      run(60 * 60_000)
      expect(tests().length).toBe(2)
    })

    describe("something in the way when the try is due does not use the try up: it looks again every 5 s", () => {
      const GATES = [
        ["an upload is running", () => (busy = true), () => (busy = false), "upload"],
        ["a reload is held", () => (held = true), () => (held = false), "held"],
        ["the page is offline", () => (nav.onLine = false), () => (nav.onLine = true), "offline"],
      ]

      it.each(GATES)("%s: no test while it is, looks every 5 s, and the page is back within 5 s of it being free", (_name, set, clear, why) => {
        leftOnLongPoll()
        const conn = socket.conn
        set()
        sinceOpen(3000 + 3 * WS_RETURN_LOOK_AGAIN_MS + 100)
        expect(FakeWebSocket.made.length).toBe(0)
        expect(results.map(([what, info]) => `${what}:${info.why}`)).toEqual(Array(4).fill(`skipped:${why}`))
        expect(results.map(([, , t]) => t - longPollOpenedAt)).toEqual([3000, 8000, 13000, 18000])
        expectUndisturbedOnLongPoll(conn)
        clear()
        run(WS_RETURN_LOOK_AGAIN_MS)
        expect(tests().length).toBe(1)
        run(3000)
        expectBackOnTheWebSocket()
      })

      it("a message still waiting for its reply: the same, and its reply arrives on the poll, once", () => {
        leftOnLongPoll()
        server.holdReplies = true
        let replied = 0
        chan.push("new_message", {body: "hello"}).receive("ok", () => (replied += 1))
        // (Phoenix gives a push 10 s for its reply; this one is released before.)
        sinceOpen(8100)
        expect(FakeWebSocket.made.length).toBe(0)
        expect(results.every(([what, info]) => what === "skipped" && info.why === "sending")).toBe(true)
        expect(results.length).toBe(2)
        server.release()
        run(50)
        expect(replied).toBe(1)
        run(WS_RETURN_LOOK_AGAIN_MS + 3000)
        expectBackOnTheWebSocket()
        expect(tests().length).toBe(1)
      })

      it("the switch is refused (reconnect_now holds a reload for an upload): it looks again 5 s later with a FRESH test, not with the old result", () => {
        leftOnLongPoll()
        heldForUpload = true
        sinceOpen(3100)
        expect(steps()).toEqual(["testing", "works", "refused"])
        heldForUpload = false
        run(WS_RETURN_LOOK_AGAIN_MS - 200)
        expect(tests().length).toBe(1)
        run(200 + 3000)
        expect(steps()).toEqual(["testing", "works", "refused", "testing", "works", "switched"])
        expect(FakeWebSocket.made.length).toBe(3) // two tests and the real one
        expectBackOnTheWebSocket()
      })

      it("the test passed but an upload began meanwhile: no switch; 5 s after it is over a FRESH test, and that one fails where websockets no longer work", () => {
        leftOnLongPoll({memorized: true})
        const conn = socket.conn
        sinceOpen(3005)
        busy = true
        run(100)
        expect(steps()).toEqual(["testing", "works", "not_switched"])
        // By the time the upload is over, websockets are blocked: the old
        // result must not be used.
        FakeWebSocket.plan = () => "blocked"
        busy = false
        run(WS_RETURN_LOOK_AGAIN_MS + 100)
        expect(steps()).toEqual(["testing", "works", "not_switched", "testing", "failed"])
        expectUndisturbedOnLongPoll(conn)
      })

      it("looks that found something in the way are not tests: after ten of them there are still three tests to fail", () => {
        leftOnLongPoll({memorized: true})
        FakeWebSocket.plan = () => "blocked"
        busy = true
        sinceOpen(3000 + 9 * WS_RETURN_LOOK_AGAIN_MS + 100)
        expect(results.length).toBe(10)
        busy = false
        run(4 * 60_000)
        expect(tests().length).toBe(3)
      })

      it("it ends 5 minutes after the poll opened: whatever was in the way, nothing is looked at after that without a wake", () => {
        leftOnLongPoll()
        busy = true
        sinceOpen(WS_RETURN_VISIBLE_END_MS - 1)
        const looks = results.length
        expect(looks).toBeGreaterThan(50)
        busy = false
        run(60 * 60_000)
        expect(results.length).toBe(looks)
        expect(FakeWebSocket.made.length).toBe(0)
        sleepThenWake()
        run(3000)
        expectBackOnTheWebSocket()
      })

      it("typing keeps its priority over the looks: after input, nothing for 60 s even when nothing is in the way any more", () => {
        leftOnLongPoll()
        busy = true
        sinceOpen(3100)
        doc.fire("keydown")
        const inputAt = Date.now()
        busy = false
        run(inputAt + WS_RETURN_IDLE_MS - 1 - Date.now())
        expect(FakeWebSocket.made.length).toBe(0)
        run(1)
        expect(tests().length).toBe(1)
      })

      it("the page goes to the background while it is looking: nothing more at all, also when it is visible again without a wake", () => {
        leftOnLongPoll()
        busy = true
        sinceOpen(8100)
        const looks = results.length
        hide()
        busy = false
        run(500)
        doc.visibilityState = "visible" // no event
        run(10 * 60_000)
        expect(results.length).toBe(looks)
        expect(FakeWebSocket.made.length).toBe(0)
      })

      it("the page is on the websocket by other means (a wake switched it) when the next look is due: it ends", () => {
        leftOnLongPoll()
        busy = true
        sinceOpen(3100)
        busy = false
        reconnectNow.returnToWebSocket("visible")
        run(60_000)
        expect(tests().length).toBe(0)
        expectBackOnTheWebSocket()
      })
    })

    it("the page is hidden when the time comes (no event seen): no test, and it has ended: nothing either when the page is visible again without a wake", () => {
      leftOnLongPoll()
      doc.visibilityState = "hidden"
      run(10_000)
      expect(FakeWebSocket.made.length).toBe(0)
      doc.visibilityState = "visible"
      run(60_000)
      expect(FakeWebSocket.made.length).toBe(0)
    })

    it("three tests at most, however short the pauses are", () => {
      leftOnLongPoll({memorized: true, returnOptions: {firstPauseMs: 1000, maxPauseMs: 2000}})
      FakeWebSocket.plan = () => "blocked"
      run(4 * 60_000)
      expect(tests().length).toBe(3)
    })

    it("a wake's test still running when a look is due: no second test beside it; it looks again", () => {
      leftOnLongPoll()
      FakeWebSocket.openMs = 1500
      sinceOpen(2500)
      expect(back.wake("visible")).toBe(true)
      sinceOpen(3100)
      expect(FakeWebSocket.made.length).toBe(1)
      expect(results.at(-1).slice(0, 2)).toEqual(["skipped", {reason: "visible_page", why: "in_flight"}])
      run(10_000)
      // The wake's test passed and switched: one test, one real websocket.
      expect(tests().length).toBe(1)
      expectBackOnTheWebSocket()
    })

    it("a switch that did not hold is counted before the next look tests: one switch in the first minute, not one every few seconds", () => {
      leftOnLongPoll()
      // The test passes, the real websocket is refused: Phoenix puts the page back on LongPoll.
      FakeWebSocket.plan = () => (viaSocket ? "blocked" : "works")
      sinceOpen(59_000)
      expect(results.filter(([what]) => what === "switched").length).toBe(1)
      expect(onLongPoll()).toBe(true)
    })

    it("the page went to the background before the time came: the try is dropped, also when it is visible again without a wake", () => {
      leftOnLongPoll()
      sinceOpen(1000)
      hide()
      run(500)
      doc.visibilityState = "visible" // no event: nothing but the old timer could act
      run(60_000)
      expect(FakeWebSocket.made.length).toBe(0)
    })

    it("a poll that opens while the page is hidden arms nothing; the wake tests", () => {
      leftOnLongPoll()
      hide()
      back.opened()
      doc.visibilityState = "visible"
      run(60_000)
      expect(FakeWebSocket.made.length).toBe(0)
      doc.visibilityState = "hidden"
      show()
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("the pause after a failed test holds for it too: the try waits for the end of the pause and is made then", () => {
      leftOnLongPoll({memorized: true})
      FakeWebSocket.plan = () => "blocked"
      hide()
      show()
      run(1000) // the wake's test failed: a minute's pause
      expect(steps()).toEqual(["testing", "failed"])
      const [, , failedAt] = results.at(-1)
      back.opened()
      run(failedAt + WS_RETURN_FIRST_PAUSE_MS - 1 - Date.now())
      expect(tests().length).toBe(1)
      run(1)
      expect(tests().length).toBe(2)
    })

    it("the dying server answers one poll, the try 3 to 8 s later fails against the dead server; when the server is back and the poll opens again, the page returns at the end of that pause, without a wake", () => {
      build({returnOptions: {visibleAfterMs: WS_RETURN_VISIBLE_AFTER_MS, random: () => 0}})
      socket.connect()
      run(100)
      chan = socket.channel("room:1", {})
      chan.join()
      run(50)
      // Going down: websockets refused, one more poll answered.
      FakeWebSocket.plan = () => "blocked"
      socket.conn.readyState = CLOSED
      socket.conn.onclose({code: 1012})
      run(100)
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
      server.down = true
      server.breakPoll()
      results.length = 0
      run(5000)
      expect(steps()).toEqual(["testing", "failed"]) // the first opening's try
      const [, , failedAt] = results.at(-1)
      run(30_000)
      // Back: the poll opens again; websockets work.
      server.down = false
      FakeWebSocket.plan = () => "works"
      run(10_000)
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
      expect(tests().length).toBe(1)
      run(failedAt + WS_RETURN_FIRST_PAUSE_MS - Date.now())
      expect(tests().length).toBe(2)
      run(3000)
      expectBackOnTheWebSocket()
    })

    it("a server restart where the poll gets through before the websocket: the page is on LongPoll for 3 to 8 s, then back, without a wake", () => {
      rnd = 0.5
      build({returnOptions: {visibleAfterMs: WS_RETURN_VISIBLE_AFTER_MS, random: () => rnd}})
      socket.connect()
      run(100)
      chan = socket.channel("room:1", {})
      chan.join()
      run(50)
      // Down: websocket closed with 1012, everything refused.
      FakeWebSocket.plan = () => "blocked"
      server.down = true
      socket.conn.readyState = CLOSED
      socket.conn.onclose({code: 1012})
      run(10_000)
      // Coming back: polls are answered, websockets a moment later.
      server.down = false
      run(6000)
      expect(onLongPoll()).toBe(true)
      expect(socket.isConnected()).toBe(true)
      FakeWebSocket.plan = () => "works"
      FakeWebSocket.made = []
      results.length = 0
      sinceOpen(5499)
      expect(FakeWebSocket.made.length).toBe(0)
      run(1)
      expect(steps()).toEqual(["testing"])
      run(3000)
      expectBackOnTheWebSocket()
    })
  })

  it("a page on the websocket is never tested", () => {
    build()
    socket.connect()
    run(100)
    FakeWebSocket.made = []
    sleepThenWake()
    run(5000)
    expect(back.wake("visible")).toBe(false)
    expect(FakeWebSocket.made.length).toBe(0)
  })
})
