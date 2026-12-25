import {describe, it, expect, beforeEach} from "vitest"
import {installReconnectNow, MIN_GAP_MS, FRESH_OPEN_MS, TEARDOWN_MAX_MS, VISIBILITY_NET_MS} from "../../js/lib/reconnect_now.js"

/**
 * Reconnect at once on foreground and network return (task 01a296f2 stage 2,
 * fixed after review). The fake socket mirrors the Phoenix Socket parts the
 * module touches: conn + connectionState/isConnected, closeWasClean,
 * reconnectTimer.reset, transport / replaceTransport / primaryPassedHealthCheck
 * / getSession (the LongPoll fallback), connect() -> transportConnect(), and
 * teardown(callback).
 *
 * Since task 01a2ab9f stage 2 an event only asks for a look, which runs in a
 * timer task after the event (so Phoenix's own handler has gone first). The
 * tests pass their own `defer` and run the queued looks with `look()`. The
 * same rules against the real Phoenix package, in every order of the three
 * events, are in reconnect_now_phoenix_wake.test.js.
 */

class FakeWebSocket {}
class FakeLongPoll {}

function fakeConn(readyState) {
  const conn = {
    readyState, // "connecting" | "open" | "closed"
    closed: 0,
    closeEvents: [],
    close() {
      conn.closed += 1
      conn.readyState = "closed"
      // LongPoll.close() defaults to code 1000; whatever onclose is set gets it.
      conn.onclose({code: 1000})
    },
  }
  return conn
}

function fakeSocket(clock) {
  const s = {
    transport: FakeWebSocket,
    conn: fakeConn("closed"),
    closeWasClean: false,
    primaryPassedHealthCheck: true,
    session: {},
    connects: 0,
    opens: [],
    resets: 0,
    socketCloses: [],
    connectionState() {
      return this.conn ? this.conn.readyState : "closed"
    },
    isConnected() {
      return this.connectionState() === "open"
    },
    reconnectTimer: {
      reset() {
        s.resets += 1
      },
    },
    getSession(key) {
      return s.session[key] || null
    },
    replaceTransport(t) {
      s.closeWasClean = true
      s.transport = t
    },
    transportConnect() {
      s.closeWasClean = false
      s.conn = fakeConn("connecting")
      s.conn.onclose = (e) => s.socketCloses.push(e.code)
      s.opens.push({at: clock.t, transport: s.transport})
    },
    connect() {
      if (s.conn) return
      s.connects += 1
      s.transportConnect()
    },
    // Phoenix's teardown: the callback comes when the old conn has closed.
    // Here the test decides when, with finishTeardown().
    teardowns: [],
    teardown(callback) {
      s.teardowns.push(callback)
    },
    finishTeardown() {
      const callback = s.teardowns.shift()
      s.conn = null
      if (callback) callback()
    },
  }
  s.conn.onclose = (e) => s.socketCloses.push(e.code)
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
    fire: (t, e = {}) => (listeners[t] || []).slice().forEach((fn) => fn(e)),
  }
}

describe("reconnect_now", () => {
  let socket, win, doc, clock, held, api, queued, deferred, waits
  // Run the looks the events asked for.
  const look = () => {
    while (queued.length) queued.shift()()
  }
  beforeEach(() => {
    queued = []
    waits = []
    deferred = 0
    clock = {t: 10_000}
    socket = fakeSocket(clock)
    win = fakeTarget()
    doc = fakeTarget()
    held = false
    api = installReconnectNow({
      socket: () => socket,
      win,
      doc,
      now: () => clock.t,
      isHeld: () => held,
      WebSocketClass: FakeWebSocket,
      defer: (fn, ms) => {
        deferred += 1
        waits.push(ms)
        queued.push(fn)
      },
    })
    // Every event is followed by its look, as the timer task would do it.
    for (const target of [win, doc]) {
      const fire = target.fire
      target.fireOnly = fire
      target.fire = (...args) => {
        fire(...args)
        look()
      }
    }
  })

  it("`online` while disconnected makes exactly one connect, with the backoff reset", () => {
    win.fire("online")
    expect(socket.connects).toBe(1)
    expect(socket.resets).toBe(1)
  })

  it("the old conn is dropped without its close reaching the socket", () => {
    socket.conn = fakeConn("connecting")
    socket.conn.onclose = (e) => socket.socketCloses.push(e.code)
    socket.transport = FakeLongPoll
    clock.t += 5000
    win.fire("online")
    expect(socket.socketCloses).toEqual([])
    expect(socket.connects).toBe(1)
  })

  it("three events within 1 s make one connect", () => {
    win.fire("online")
    socket.conn.readyState = "closed" // the attempt failed fast
    clock.t += 300
    doc.fire("visibilitychange")
    clock.t += 300
    doc.fire("resume")
    expect(socket.connects).toBe(1)

    clock.t += MIN_GAP_MS
    doc.fire("resume")
    expect(socket.connects).toBe(2)
  })

  it("an event while connected, or during a fresh websocket open, makes none", () => {
    socket.conn.readyState = "open"
    win.fire("online")
    doc.fire("resume")
    expect(socket.connects).toBe(0)

    // Phoenix's own backoff retry started a websocket open just now.
    socket.conn = null
    socket.connect()
    socket.connects = 0
    clock.t += FRESH_OPEN_MS - 1
    win.fire("online")
    doc.fire("visibilitychange")
    expect(socket.connects).toBe(0)
  })

  it("a websocket stuck in connecting for longer than a fresh open is retried", () => {
    socket.conn = null
    socket.connect()
    socket.connects = 0
    clock.t += FRESH_OPEN_MS + 1
    win.fire("online")
    expect(socket.connects).toBe(1)
  })

  describe("after the LongPoll fallback (closeAndRetry leaves readyState connecting)", () => {
    beforeEach(() => {
      socket.transport = FakeLongPoll
      socket.conn = fakeConn("connecting")
      socket.conn.onclose = (e) => socket.socketCloses.push(e.code)
      socket.transportConnect = ((orig) =>
        function () {
          return orig.apply(this, arguments)
        })(socket.transportConnect)
      clock.t += 300 // a LongPoll retry is always "connecting"; age does not matter
    })

    it("online gives exactly one attempt, back on the websocket transport", () => {
      win.fire("online")
      expect(socket.connects).toBe(1)
      expect(socket.opens.at(-1).transport).toBe(FakeWebSocket)
      expect(socket.socketCloses).toEqual([])
    })

    it("a three-event burst still gives one", () => {
      win.fire("online")
      clock.t += 200
      doc.fire("resume")
      clock.t += 200
      doc.fire("visibilitychange")
      expect(socket.connects).toBe(1)
    })

    it("a memorized fallback (the websocket never worked here) stays on LongPoll", () => {
      socket.session["phx:fallback:LongPoll"] = "true"
      win.fire("online")
      expect(socket.connects).toBe(1)
      expect(socket.opens.at(-1).transport).toBe(FakeLongPoll)
    })

    it("a page whose websocket never passed the health check stays on LongPoll", () => {
      socket.primaryPassedHealthCheck = false
      win.fire("online")
      expect(socket.opens.at(-1).transport).toBe(FakeLongPoll)
    })
  })

  it("a clean close (a deliberate disconnect) makes none", () => {
    socket.closeWasClean = true
    win.fire("online")
    doc.fire("resume")
    expect(socket.connects).toBe(0)
  })

  it("resume and visible each reconnect; pageshow (LiveView reloads on a bfcache restore) and hidden do not", () => {
    const fire = [() => doc.fire("resume"), () => doc.fire("visibilitychange")]
    for (const f of fire) {
      socket.conn.readyState = "closed"
      clock.t += MIN_GAP_MS
      f()
    }
    expect(socket.connects).toBe(2)

    socket.conn.readyState = "closed"
    clock.t += MIN_GAP_MS
    win.fire("pageshow", {persisted: true})
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
    expect(socket.connects).toBe(2)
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

  describe("one wake, one reconnect (task 01a2ab9f stage 2)", () => {
    it("an event does not act by itself: the connect comes with the look after it", () => {
      win.fireOnly("online")
      expect(socket.connects).toBe(0)
      look()
      expect(socket.connects).toBe(1)
    })

    it("a burst of the three events shares one look and makes one connect", () => {
      win.fireOnly("online")
      doc.fireOnly("visibilitychange")
      doc.fireOnly("resume")
      expect(deferred).toBe(1)
      look()
      expect(socket.connects).toBe(1)
    })

    it("does nothing when Phoenix started a connection between the event and the look", () => {
      doc.fireOnly("visibilitychange")
      // Phoenix's own visibilitychange handler: teardown, then connect.
      socket.conn = null
      socket.connect()
      look()
      expect(socket.connects).toBe(1) // Phoenix's, not a second one
      expect(socket.resets).toBe(0)
    })

    it("a connection Phoenix started for the wake is left alone on a memorized LongPoll fallback too", () => {
      socket.transport = FakeLongPoll
      socket.session["phx:fallback:LongPoll"] = "true"
      doc.fireOnly("visibilitychange")
      socket.conn = null
      socket.connect() // Phoenix reconnects, on LongPoll: "connecting" again
      look()
      expect(socket.connects).toBe(1)
      expect(socket.opens.length).toBe(1)
    })

    it("the return from LongPoll to the websocket still happens after Phoenix reconnected on LongPoll", () => {
      socket.transport = FakeLongPoll
      doc.fireOnly("visibilitychange")
      socket.conn = null
      socket.connect() // Phoenix, still on LongPoll
      look()
      expect(socket.opens.map((o) => o.transport)).toEqual([FakeLongPoll, FakeWebSocket])
      expect(socket.socketCloses).toEqual([]) // the dropped poll's close did not reach the socket
    })

    it("`resume` and `online` while the page is hidden do nothing, and ask for no look", () => {
      doc.visibilityState = "hidden"
      doc.fireOnly("resume")
      win.fireOnly("online")
      expect(deferred).toBe(0)
      look()
      expect(socket.connects).toBe(0)

      doc.visibilityState = "visible"
      doc.fire("visibilitychange")
      expect(socket.connects).toBe(1)
    })

    it("a look that finds the page hidden again does nothing", () => {
      win.fireOnly("online")
      doc.visibilityState = "hidden"
      look()
      expect(socket.connects).toBe(0)
    })

    it("while Phoenix's teardown is under way the look waits, and looks again when it is over", () => {
      socket.conn.readyState = "closing"
      doc.fireOnly("visibilitychange")
      socket.teardown(() => socket.connect()) // Phoenix: teardown(() => this.connect())
      look()
      expect(socket.connects).toBe(0)

      clock.t += 450
      socket.finishTeardown() // the old conn closed; Phoenix connects
      expect(socket.connects).toBe(1)
      expect(socket.resets).toBe(0) // and this module added nothing
    })

    it("a teardown that ends without a connection is followed by this module's own", () => {
      socket.conn.readyState = "closing"
      win.fireOnly("online")
      socket.teardown(() => {}) // e.g. Phoenix's heartbeat timeout: it only schedules a backoff retry
      look()
      expect(socket.connects).toBe(0)
      clock.t += 150
      socket.finishTeardown()
      expect(socket.connects).toBe(1)
      expect(socket.resets).toBe(1)
    })

    it("a teardown older than TEARDOWN_MAX_MS (stopped by a frozen page) is not waited for", () => {
      socket.conn.readyState = "closing"
      socket.teardown(() => socket.connect())
      clock.t += TEARDOWN_MAX_MS
      win.fire("online")
      expect(socket.connects).toBe(1)
    })

    it("`online` on a page that loaded visible and got no visibilitychange yet acts at once (the note starts as visible)", () => {
      win.fireOnly("online")
      expect(waits).toEqual([0])
    })

    it("`resume` on a visible page whose last visibilitychange said hidden only sets the safety net, once per burst", () => {
      doc.visibilityState = "hidden"
      doc.fireOnly("visibilitychange")
      doc.visibilityState = "visible" // reported visible, the event is still to come
      doc.fireOnly("resume")
      win.fireOnly("online")
      expect(waits).toEqual([VISIBILITY_NET_MS])
      expect(socket.connects).toBe(0)

      doc.fireOnly("visibilitychange")
      expect(waits).toEqual([VISIBILITY_NET_MS, 0]) // the look follows the visibilitychange
      look()
      expect(socket.connects).toBe(1)

      clock.t += MIN_GAP_MS
      socket.conn.readyState = "closed"
      win.fireOnly("online") // the note says visible: at once
      expect(waits.at(-1)).toBe(0)
    })

    it("leaves the events alone for other listeners", () => {
      const seen = []
      const event = (type) => ({
        type,
        stopPropagation: () => seen.push("stopped"),
        stopImmediatePropagation: () => seen.push("stopped"),
        preventDefault: () => seen.push("prevented"),
      })
      win.addEventListener("online", (e) => seen.push(e.type))
      doc.addEventListener("resume", (e) => seen.push(e.type))
      doc.addEventListener("visibilitychange", (e) => seen.push(e.type))
      win.fire("online", event("online"))
      doc.fire("resume", event("resume"))
      doc.fire("visibilitychange", event("visibilitychange"))
      expect(seen).toEqual(["online", "resume", "visibilitychange"])
    })
  })
})
