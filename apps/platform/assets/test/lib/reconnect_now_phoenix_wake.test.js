import {describe, it, expect, beforeEach, afterEach, vi} from "vitest"

/**
 * One wake, one reconnect (task 01a2ab9f stage 2), against the REAL Phoenix
 * package the app bundles (see reconnect_now_phoenix_contract.test.js for how
 * it is resolved).
 *
 * Phoenix registers its own `visibilitychange` listener on `window` when the
 * module-level `window` exists, so a small window and document are put in
 * place BEFORE the package is imported (vi.hoisted runs first). An event
 * fired on the document reaches the document's listeners and then the
 * window's, as it does in a browser, and honours stopPropagation.
 *
 * A "transport connection started" is one call of Phoenix's
 * Socket#transportConnect: every connection Phoenix or reconnect_now.js
 * starts goes through it, on either transport.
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
        for (const fn of (listeners[event.type] || []).slice()) {
          if (event.halted) return
          fn(event)
        }
        if (parent && !event.stopped) parent.deliver(event)
      },
      fire(type) {
        const event = {
          type,
          stopped: false,
          halted: false,
          stopPropagation() {
            event.stopped = true
          },
          stopImmediatePropagation() {
            event.stopped = true
            event.halted = true
          },
        }
        t.deliver(event)
      },
      reset() {
        // Keep nothing from the test before. Phoenix adds its listeners per
        // Socket and never removes them.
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
  // The real LongPoll transport polls through XMLHttpRequest. These requests
  // never answer: a poll that was started stays "connecting".
  class FakeXHR {
    open() {}
    setRequestHeader() {}
    send() {}
    abort() {}
  }
  win.XMLHttpRequest = FakeXHR
  globalThis.window = win
  globalThis.document = doc
  globalThis.XMLHttpRequest = FakeXHR
  return {win, doc}
})

import {Socket, LongPoll} from "../../../deps/phoenix"
import {installReconnectNow, VISIBILITY_NET_MS} from "../../js/lib/reconnect_now.js"

const {win, doc} = env

const CONNECTING = 0
const OPEN = 1
const CLOSING = 2
const CLOSED = 3

// A websocket that counts itself. It behaves like a browser's on close():
// CLOSING at once, CLOSED a moment later, and a socket closed before it ever
// opened reports an error first (which is what Phoenix reads as "the
// websocket failed").
class FakeWebSocket {
  static made = []
  constructor(url) {
    this.url = url
    this.readyState = CONNECTING
    this.bufferedAmount = 0
    this.mute = false // dead but still reported open: nothing comes back
    this.closeLagMs = 1 // close() to CLOSED; null: never reported closed
    FakeWebSocket.made.push(this)
  }
  send(data) {
    const [, ref, topic, event] = JSON.parse(data)
    if (topic === "phoenix" && event === "heartbeat") {
      setTimeout(() => {
        if (this.readyState === OPEN && !this.mute) this.onmessage({data: JSON.stringify([null, ref, "phoenix", "phx_reply", {status: "ok", response: {}}])})
      }, 1)
    }
  }
  // The server accepted.
  accept() {
    this.readyState = OPEN
    this.onopen()
  }
  // The network or the operating system killed it.
  die() {
    this.readyState = CLOSED
    this.onclose({code: 1006})
  }
  // It is on its way down and reports closed `ms` from now (never, if null).
  startClosing(ms) {
    this.readyState = CLOSING
    if (ms !== null) setTimeout(() => this.die(), ms)
  }
  close(code) {
    if (this.readyState >= CLOSING) return
    const neverOpened = this.readyState === CONNECTING
    this.readyState = CLOSING
    if (this.closeLagMs === null) return
    setTimeout(() => {
      this.readyState = CLOSED
      if (neverOpened) this.onerror({type: "error"})
      this.onclose({code: neverOpened ? 1006 : code || 1005})
    }, this.closeLagMs)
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

function fire(type) {
  if (type === "online") win.fire("online")
  else doc.fire(type)
}

describe("one wake, one reconnect, with the real Phoenix Socket", () => {
  let socket, started, held

  // A page whose websocket worked (health check passed), with reconnect_now
  // installed the way app.js does it.
  function page() {
    const store = {}
    socket = new Socket("ws://app.test/live", {
      transport: FakeWebSocket,
      longPollFallbackMs: 2500,
      sessionStorage: {getItem: (k) => store[k] || null, setItem: (k, v) => (store[k] = v)},
    })
    const original = socket.transportConnect
    socket.transportConnect = function countedTransportConnect(...args) {
      started.push(this.transport === LongPoll ? "longpoll" : "ws")
      return original.apply(this, args)
    }
    installReconnectNow({socket: () => socket, win, doc, isHeld: () => held, WebSocketClass: FakeWebSocket})
    socket.connect()
    socket.conn.accept()
    vi.advanceTimersByTime(50)
    expect(socket.primaryPassedHealthCheck).toBe(true)
    expect(started).toEqual(["ws"])
  }

  function hide() {
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
  }

  // The phone slept: the page went to the background and the socket died there.
  function sleepWithDeadSocket() {
    hide()
    socket.conn.die()
    vi.advanceTimersByTime(5000)
    expect(socket.isConnected()).toBe(false)
    started.length = 0
  }

  // Fire the wake. With `hiddenUntilVisible`, `resume` and `online` that come
  // before `visibilitychange` find the page still hidden, as on a phone.
  function wake(order, {hiddenUntilVisible = false} = {}) {
    if (!hiddenUntilVisible) doc.visibilityState = "visible"
    for (const type of order) {
      if (type === "visibilitychange") doc.visibilityState = "visible"
      fire(type)
    }
  }

  // Let time pass (past the fallback threshold, the minimum gap and
  // Phoenix's longest teardown wait). The server accepts a websocket 20 ms
  // after it was started, unless it was closed before that.
  function settle() {
    for (let i = 0; i < 300; i++) {
      vi.advanceTimersByTime(20)
      const conn = socket.conn
      if (conn instanceof FakeWebSocket && conn.readyState === CONNECTING) conn.accept()
    }
  }

  function expectOneWebSocketReconnect() {
    expect(started).toEqual(["ws"])
    expect(socket.transport).toBe(FakeWebSocket)
    expect(socket.isConnected()).toBe(true)
  }

  beforeEach(() => {
    vi.useFakeTimers()
    win.reset()
    doc.reset()
    doc.visibilityState = "visible"
    FakeWebSocket.made = []
    started = []
    held = false
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it("Phoenix listens for visibilitychange on the window in this setup (the premise of every test here)", () => {
    page()
    sleepWithDeadSocket()
    wake(["visibilitychange"])
    expect(started).toEqual(["ws"]) // before any timer ran: Phoenix's own handler
  })

  describe("socket closed at the wake", () => {
    it.each(ORDERS)("%s, %s, %s with the page visible: one connection, on the websocket", (...order) => {
      page()
      sleepWithDeadSocket()
      wake(order)
      settle()
      expectOneWebSocketReconnect()
    })

    it.each(ORDERS)("%s, %s, %s with the page hidden until visibilitychange: one connection, on the websocket", (...order) => {
      page()
      sleepWithDeadSocket()
      wake(order, {hiddenUntilVisible: true})
      settle()
      expectOneWebSocketReconnect()
    })

    it("`resume` and `online` while hidden start nothing, however long the page stays hidden", () => {
      page()
      sleepWithDeadSocket()
      fire("resume")
      fire("online")
      vi.advanceTimersByTime(3000)
      expect(started).toEqual([])
    })

    it("`online` with the page visible (the network came back in front) reconnects at once", () => {
      page()
      socket.conn.die()
      vi.advanceTimersByTime(700) // Phoenix's backoff has tried and failed a few times by now
      for (const ws of FakeWebSocket.made) if (ws.readyState === CONNECTING) ws.die()
      vi.advanceTimersByTime(1100)
      for (const ws of FakeWebSocket.made) if (ws.readyState === CONNECTING) ws.die()
      started.length = 0
      fire("online")
      vi.advanceTimersByTime(1)
      expect(started.length).toBe(1)
    })
  })

  describe("socket closed at the very moment of the wake (the retry timer of that close is still pending)", () => {
    // Phoenix answers an unclean close by scheduling a retry, 10 ms later on
    // the first try. With the 1.8.5 client a wake inside those 10 ms ended
    // on LongPoll: the retry timer left from the close tore down the
    // websocket Phoenix had just started (measured 5 of 5 with the close
    // 0 ms before the wake), and reconnect_now cancelled that timer. Since
    // 1.8.19 the client cancels it itself and reconnect_now does nothing
    // about it, so these tests now hold the CLIENT to it: run against a
    // client that does not (1.8.5), 25 of them fail with ws, longpoll, ws.
    function dieJustBeforeTheWake(gapMs) {
      hide()
      vi.advanceTimersByTime(5000)
      socket.conn.die()
      vi.advanceTimersByTime(gapMs)
      expect(started).toEqual(["ws"]) // page()'s own; nothing since
      started.length = 0
    }

    const GAPS = [0, 1, 5, 9]

    it.each(GAPS.flatMap((gap) => ORDERS.map((order) => [gap, ...order])))(
      "closed %i ms before %s, %s, %s: one connection, on the websocket",
      (gap, ...order) => {
        page()
        dieJustBeforeTheWake(gap)
        wake(order)
        settle()
        expectOneWebSocketReconnect()
      },
    )

    it("the websocket Phoenix started at the wake is the very one still open afterwards", () => {
      page()
      dieJustBeforeTheWake(0)
      wake(["visibilitychange", "resume", "online"])
      expect(started).toEqual(["ws"])
      const fresh = socket.conn
      settle()
      expect(socket.conn).toBe(fresh)
      expect(socket.isConnected()).toBe(true)
    })

    it("the retry is cancelled for this wake only: when the new websocket is refused, Phoenix's next retry still connects", () => {
      page()
      dieJustBeforeTheWake(0)
      wake(["visibilitychange", "resume", "online"])
      vi.advanceTimersByTime(5)
      const refused = socket.conn
      refused.die()
      settle()
      expect(socket.conn).not.toBe(refused)
      expect(socket.isConnected()).toBe(true)
    })

    it("the websocket Phoenix started at the wake has already been refused when the look runs: the retry of THAT close is kept and connects", () => {
      page()
      dieJustBeforeTheWake(0)
      wake(["visibilitychange"])
      expect(started).toEqual(["ws"])
      socket.conn.die() // refused before any timer ran; Phoenix schedules its retry
      settle()
      expect(started).toEqual(["ws", "ws"])
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
    })

    it("a close 10 ms or more before the wake needs no cancelling: the retry ran while hidden and started nothing", () => {
      page()
      dieJustBeforeTheWake(10)
      wake(["visibilitychange", "resume", "online"])
      settle()
      expectOneWebSocketReconnect()
    })
  })

  describe("`resume` or `online` in an earlier task than visibilitychange, the page already reported visible", () => {
    const CASES = ["resume", "online"].flatMap((first) => [0, 10, 50].map((gap) => [first, gap]))

    it.each(CASES)("%s, then visibilitychange %i ms later: one connection, on the websocket", (first, gap) => {
      page()
      sleepWithDeadSocket()
      doc.visibilityState = "visible"
      fire(first)
      vi.advanceTimersByTime(gap) // the timer tasks in between run
      // Since 1.8.19 the client itself reconnects on the document's `resume`
      // when the page reports visible; `online` it still leaves to us, and we
      // wait for the visibilitychange.
      expect(started).toEqual(first === "resume" ? ["ws"] : [])
      fire("visibilitychange")
      settle()
      expectOneWebSocketReconnect()
    })

    it("no visibilitychange comes at all: the safety net looks after VISIBILITY_NET_MS, one connection", () => {
      page()
      sleepWithDeadSocket()
      doc.visibilityState = "visible"
      fire("online")
      vi.advanceTimersByTime(VISIBILITY_NET_MS - 1)
      expect(started).toEqual([])
      vi.advanceTimersByTime(1)
      expect(started).toEqual(["ws"])
      settle()
      expectOneWebSocketReconnect()
    })
  })

  describe("socket still CLOSING at the wake (Phoenix's teardown waits for it in steps of 150 ms)", () => {
    function sleepWithClosingSocket() {
      hide()
      const old = socket.conn
      old.readyState = CLOSING
      vi.advanceTimersByTime(5000)
      started.length = 0
      return old
    }

    it.each(ORDERS)("%s, %s, %s, closed 400 ms after the wake: one connection, on the websocket", (...order) => {
      page()
      const old = sleepWithClosingSocket()
      old.startClosing(400)
      wake(order)
      settle()
      expectOneWebSocketReconnect()
    })

    it.each(ORDERS)("%s, %s, %s, never reported closed: one connection, on the websocket", (...order) => {
      page()
      const old = sleepWithClosingSocket()
      old.startClosing(null)
      wake(order)
      settle()
      expectOneWebSocketReconnect()
    })

    it("the reconnect does not wait for the old conn: it starts with the wake", () => {
      page()
      const old = sleepWithClosingSocket()
      old.startClosing(null)
      wake(["visibilitychange", "resume", "online"])
      vi.advanceTimersByTime(1)
      expect(started).toEqual(["ws"])
      settle()
      expectOneWebSocketReconnect()
    })
  })

  describe("Phoenix's heartbeat-timeout teardown still under way at the wake (it ends by scheduling a retry, not by connecting)", () => {
    // The socket died without a close while the page was hidden. Phoenix's
    // heartbeat goes unanswered, heartbeatTimeout() starts a teardown, and
    // the old conn takes `closeLagMs` to report closed (null: never). The
    // wake comes 50 ms into that teardown.
    function sleepIntoHeartbeatTeardown(closeLagMs) {
      const timeout = vi.spyOn(socket, "heartbeatTimeout")
      const old = socket.conn
      old.mute = true
      old.closeLagMs = closeLagMs
      hide()
      vi.advanceTimersByTime(60_000 - 50 - 1) // page() left the clock 50 ms after the open
      expect(timeout).not.toHaveBeenCalled()
      vi.advanceTimersByTime(1)
      expect(timeout).toHaveBeenCalledTimes(1)
      expect(socket.connectionState()).toBe("closing")
      vi.advanceTimersByTime(50)
      started.length = 0
    }

    it.each(ORDERS)("%s, %s, %s, old conn closed after 400 ms: one connection, on the websocket", (...order) => {
      page()
      sleepIntoHeartbeatTeardown(400)
      wake(order)
      settle()
      expectOneWebSocketReconnect()
    })

    it.each(ORDERS)("%s, %s, %s, old conn never reported closed: one connection, on the websocket", (...order) => {
      page()
      sleepIntoHeartbeatTeardown(null)
      wake(order)
      settle()
      expectOneWebSocketReconnect()
    })

    it("the new connection is the very one still open afterwards, and it started with the wake", () => {
      page()
      sleepIntoHeartbeatTeardown(null)
      wake(["visibilitychange", "resume", "online"])
      vi.advanceTimersByTime(1)
      expect(started).toEqual(["ws"])
      const fresh = socket.conn
      settle()
      expect(socket.conn).toBe(fresh)
      expect(socket.isConnected()).toBe(true)
    })

    it("the new websocket failed before the old teardown ended, with code 1000: the client retries that close by itself now, and the old teardown's retry is dropped", () => {
      page()
      sleepIntoHeartbeatTeardown(null)
      wake(["visibilitychange", "resume", "online"])
      vi.advanceTimersByTime(1)
      expect(started).toEqual(["ws"])
      const failed = socket.conn
      failed.readyState = CLOSED
      // The 1.8.5 client scheduled no retry for a close with 1000 and the old
      // teardown's retry had to be kept for this case; since 1.8.19 any close
      // the client did not ask for is retried.
      failed.onclose({code: 1000})
      settle()
      expect(started).toEqual(["ws", "ws"])
      expect(socket.conn).not.toBe(failed)
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
    })

    it("the new connection failed with an unclean close (Phoenix retries that by itself): the page still gets a connection", () => {
      page()
      sleepIntoHeartbeatTeardown(null)
      wake(["visibilitychange", "resume", "online"])
      vi.advanceTimersByTime(1)
      const failed = socket.conn
      failed.die() // refused: Phoenix schedules its own backoff retry
      settle()
      expect(socket.conn).not.toBe(failed)
      expect(socket.isConnected()).toBe(true)
    })
  })

  describe("page on LongPoll after the websocket had worked", () => {
    function fallenBackToLongPoll() {
      page()
      // What Phoenix's connectWithFallback does after a failed websocket retry.
      socket.replaceTransport(LongPoll)
      socket.transportConnect()
      vi.advanceTimersByTime(5)
      expect(socket.transport).toBe(LongPoll)
      expect(socket.isConnected()).toBe(false)
      hide()
      vi.advanceTimersByTime(5000)
      started.length = 0
    }

    it.each(ORDERS)("%s, %s, %s: the wake brings it back to the websocket", (...order) => {
      fallenBackToLongPoll()
      wake(order)
      settle()
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
      expect(started.filter((t) => t === "ws")).toEqual(["ws"])
    })

    it("a memorized fallback (the websocket never worked here) stays on LongPoll with one connection", () => {
      fallenBackToLongPoll()
      socket.storeSession("phx:fallback:LongPoll", "true")
      wake(["visibilitychange", "resume", "online"])
      vi.advanceTimersByTime(50)
      expect(started).toEqual(["longpoll"])
      expect(socket.transport).toBe(LongPoll)
    })
  })

  it.each(ORDERS)("healthy socket, %s, %s, %s: nothing is started", (...order) => {
    page()
    hide()
    vi.advanceTimersByTime(5000)
    started.length = 0
    const conn = socket.conn
    wake(order)
    vi.advanceTimersByTime(6000)
    expect(started).toEqual([])
    expect(socket.conn).toBe(conn)
    expect(socket.isConnected()).toBe(true)
  })

  it("a held reload (busy upload) still skips the attempt", () => {
    page()
    socket.conn.die()
    vi.advanceTimersByTime(700)
    for (const ws of FakeWebSocket.made) if (ws.readyState === CONNECTING) ws.die()
    vi.advanceTimersByTime(1100)
    for (const ws of FakeWebSocket.made) if (ws.readyState === CONNECTING) ws.die()
    started.length = 0
    held = true
    fire("online")
    vi.advanceTimersByTime(1)
    expect(started).toEqual([])
  })

  it("other listeners on the three events still receive them, whether added before or after", () => {
    const seen = []
    for (const type of ["visibilitychange", "resume"]) doc.addEventListener(type, () => seen.push(`before:${type}`))
    win.addEventListener("online", () => seen.push("before:online"))
    page()
    for (const type of ["visibilitychange", "resume"]) doc.addEventListener(type, () => seen.push(`after:${type}`))
    win.addEventListener("online", () => seen.push("after:online"))
    win.addEventListener("visibilitychange", () => seen.push("window:visibilitychange"))
    sleepWithDeadSocket()
    seen.length = 0
    wake(["visibilitychange", "resume", "online"])
    expect(seen).toEqual([
      "before:visibilitychange",
      "after:visibilitychange",
      "window:visibilitychange",
      "before:resume",
      "after:resume",
      "before:online",
      "after:online",
    ])
  })
})
