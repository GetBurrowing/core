import {describe, it, expect, beforeEach} from "vitest"
import {installReconnectNow, MIN_GAP_MS, FRESH_OPEN_MS, VISIBILITY_NET_MS} from "../../js/lib/reconnect_now.js"

/**
 * Reconnect at once on foreground and network return (task 01a296f2 stage 2,
 * fixed after review). The fake socket mirrors the Phoenix Socket parts the
 * module touches: connection (with its `ended` mark) and the read-only conn
 * over it (Phoenix 1.8.19) + connectionState/isConnected, closeWasClean,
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

// As in Phoenix 1.8.19: the socket holds a `connection` wrapping the transport.
function setConn(s, conn) {
  s.connection = conn ? {transport: conn, ended: false} : null
}

function fakeSocket(clock) {
  const s = {
    transport: FakeWebSocket,
    connection: null,
    // Read-only, as in Phoenix: assigning it throws in module code.
    get conn() {
      return s.connection && s.connection.transport
    },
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
      setConn(s, fakeConn("connecting"))
      s.conn.onclose = (e) => s.socketCloses.push(e.code)
      s.opens.push({at: clock.t, transport: s.transport})
    },
    connect() {
      if (s.connection && !s.connection.ended) return
      s.connects += 1
      s.transportConnect()
    },
    // Phoenix's teardown: the callback comes when the old conn has closed.
    // Here the test decides when, with finishTeardown().
    teardowns: [],
    teardown(callback) {
      s.teardowns.push(callback)
    },
    finishTeardown(old) {
      const callback = s.teardowns.shift()
      if (s.conn === old) s.conn = null
      if (callback) callback()
    },
  }
  setConn(s, fakeConn("closed"))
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
    setConn(socket, fakeConn("connecting"))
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
    setConn(socket, null)
    socket.connect()
    socket.connects = 0
    clock.t += FRESH_OPEN_MS - 1
    win.fire("online")
    doc.fire("visibilitychange")
    expect(socket.connects).toBe(0)
  })

  it("a websocket stuck in connecting for longer than a fresh open is retried", () => {
    setConn(socket, null)
    socket.connect()
    socket.connects = 0
    clock.t += FRESH_OPEN_MS + 1
    win.fire("online")
    expect(socket.connects).toBe(1)
  })

  describe("after the LongPoll fallback (closeAndRetry leaves readyState connecting)", () => {
    beforeEach(() => {
      socket.transport = FakeLongPoll
      setConn(socket, fakeConn("connecting"))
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

    it("starts nothing when Phoenix started a connection between the event and the look, and cancels the retry left from the old close", () => {
      doc.fireOnly("visibilitychange")
      // Phoenix's own visibilitychange handler: teardown, then connect.
      socket.conn = null
      socket.connect()
      look()
      expect(socket.connects).toBe(1) // Phoenix's, not a second one
      // The retry timer of the old close would tear Phoenix's new websocket
      // down (extension of stage 2; the real package shows it in
      // reconnect_now_phoenix_wake.test.js).
      expect(socket.resets).toBe(1)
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

    describe("a Phoenix teardown still under way at the wake", () => {
      let old
      beforeEach(() => {
        old = socket.conn
        old.readyState = "closing"
      })

      it("is not waited for: the look connects at once", () => {
        socket.teardown(() => socket.connect()) // Phoenix: teardown(() => this.connect())
        doc.fire("visibilitychange")
        expect(socket.connects).toBe(1)
        socket.finishTeardown(old) // Phoenix's connect() finds the new conn and returns
        expect(socket.connects).toBe(1)
      })

      it("a retry scheduled when it ends is cancelled while the newer websocket is opening or open", () => {
        socket.teardown(() => {}) // Phoenix's heartbeat timeout: () => this.reconnectTimer.scheduleTimeout()
        win.fire("online")
        expect(socket.resets).toBe(1) // the attempt's own reset
        socket.finishTeardown(old)
        expect(socket.resets).toBe(2)

        socket.teardown(() => {})
        const open = socket.conn
        open.readyState = "open"
        socket.conn = fakeConn("connecting")
        socket.finishTeardown(open)
        expect(socket.resets).toBe(3)
      })

      it("the retry is kept when the newer connection has already failed", () => {
        socket.teardown(() => {})
        win.fire("online")
        socket.conn.readyState = "closed"
        socket.finishTeardown(old)
        expect(socket.resets).toBe(1)
      })

      it("the retry is kept when no newer connection was made, and on LongPoll", () => {
        socket.teardown(() => {})
        socket.finishTeardown(old)
        expect(socket.resets).toBe(0)

        socket.transport = FakeLongPoll
        socket.conn = old
        socket.teardown(() => {})
        socket.conn = fakeConn("connecting") // a LongPoll retry loop reads "connecting" too
        socket.finishTeardown(old)
        expect(socket.resets).toBe(0)
      })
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

    describe("installed while the page is hidden (a page loaded in the background): the note starts as hidden", () => {
      let bgWin, bgDoc, bgSocket, bgQueued, nets
      const run = () => {
        while (bgQueued.length) bgQueued.shift().fn()
      }
      beforeEach(() => {
        bgWin = fakeTarget()
        bgDoc = fakeTarget()
        bgDoc.visibilityState = "hidden"
        bgSocket = fakeSocket(clock)
        bgQueued = []
        nets = 0
        installReconnectNow({
          socket: () => bgSocket,
          win: bgWin,
          doc: bgDoc,
          now: () => clock.t,
          WebSocketClass: FakeWebSocket,
          defer: (fn, ms) => bgQueued.push({fn, ms}),
          onNet: () => (nets += 1),
        })
        bgDoc.visibilityState = "visible" // reported visible; no visibilitychange received yet
      })

      it("`resume` and `online` do nothing until the visibilitychange comes", () => {
        bgDoc.fire("resume")
        bgWin.fire("online")
        expect(bgQueued.map((q) => q.ms)).toEqual([VISIBILITY_NET_MS]) // only the safety net
        expect(bgSocket.connects).toBe(0)

        bgDoc.fire("visibilitychange")
        expect(bgQueued.map((q) => q.ms)).toEqual([VISIBILITY_NET_MS, 0])
        bgQueued.pop().fn() // the look after the visibilitychange
        expect(bgSocket.connects).toBe(1)
        run() // the safety net, later: nothing left to do
        expect(bgSocket.connects).toBe(1)
        expect(nets).toBe(0) // the visibilitychange came: the net was not needed
      })

      it("no visibilitychange comes: the safety net looks after VISIBILITY_NET_MS", () => {
        bgWin.fire("online")
        expect(bgSocket.connects).toBe(0)
        expect(nets).toBe(0)
        clock.t += VISIBILITY_NET_MS
        run()
        expect(bgSocket.connects).toBe(1)
        expect(nets).toBe(1) // reported to the hook, once
      })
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
