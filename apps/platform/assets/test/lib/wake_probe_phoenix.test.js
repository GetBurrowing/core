import {describe, it, expect, beforeEach, afterEach, vi} from "vitest"

/**
 * The wake probe against the REAL Phoenix package the app bundles (task
 * 01a2ab9f stage 4), wired to reconnect_now.js the way the app will wire it:
 *
 *   reconnect_now's look of a wake that finds the socket connected
 *     -> wake_probe.probe(reason)            (option onConnectedWake)
 *   the probe's silence at the deadline
 *     -> reconnect_now.dropDead(reason, conn) (option drop)
 *
 * The window, the document and the event delivery are the ones of
 * reconnect_now_phoenix_wake.test.js: Phoenix registers its own
 * `visibilitychange` listener on `window` at construction, so both are put
 * in place before the package is imported. Here XMLHttpRequest also talks to
 * a small long-poll server, so the real LongPoll transport can be healthy.
 *
 * A "transport connection started" is one call of Socket#transportConnect.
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
        for (const type of Object.keys(listeners)) delete listeners[type]
      },
    }
    return t
  }
  const win = target(null)
  const doc = target(win)
  doc.visibilityState = "visible"
  // The client reads "hidden" from the window's document (Phoenix 1.8.19).
  win.document = doc

  // The long-poll end of the server. The first GET opens the session (410
  // with a token, as Phoenix's LongPoll expects); later GETs wait for
  // messages; a POST carries the client's frames, and a heartbeat among them
  // is answered through the waiting GET. `dead`: nothing is answered at all.
  const poll = {
    dead: false,
    opened: false,
    waiting: null,
    outbox: [],
    posted: [], // every frame the client sent, decoded
    reset() {
      poll.dead = false
      poll.opened = false
      poll.waiting = null
      poll.outbox = []
      poll.posted = []
    },
    flush() {
      if (!poll.waiting || poll.outbox.length === 0) return
      const req = poll.waiting
      poll.waiting = null
      req.respond({status: 200, token: "t", messages: poll.outbox.splice(0)})
    },
    handle(req) {
      if (req.method === "GET") {
        if (poll.dead) return
        if (!poll.opened) {
          poll.opened = true
          return req.respond({status: 410, token: "t"})
        }
        poll.waiting = req
        return poll.flush()
      }
      for (const line of String(req.body).split("\n")) {
        const [, ref, topic, event] = JSON.parse(line)
        poll.posted.push({ref, topic, event})
        if (!poll.dead && topic === "phoenix" && event === "heartbeat") {
          poll.outbox.push(JSON.stringify([null, ref, "phoenix", "phx_reply", {status: "ok", response: {}}]))
        }
      }
      if (poll.dead) return
      req.respond({status: 200})
      poll.flush()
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
      setTimeout(() => {
        if (!this.aborted) poll.handle(this)
      }, 1)
    }
    abort() {
      this.aborted = true
    }
    respond(obj) {
      if (this.aborted || this.readyState === 4) return
      this.readyState = 4
      this.responseText = JSON.stringify(obj)
      this.onreadystatechange()
    }
  }
  win.XMLHttpRequest = FakeXHR
  globalThis.window = win
  globalThis.document = doc
  globalThis.XMLHttpRequest = FakeXHR
  return {win, doc, poll}
})

import {Socket, LongPoll} from "../../../deps/phoenix"
import {installReconnectNow} from "../../js/lib/reconnect_now.js"
import {createWakeProbe, WAKE_PROBE_DEADLINE_MS, WAKE_PROBE_GRACE_MS} from "../../js/lib/wake_probe.js"
import {createReconnectEscalation} from "../../js/lib/reconnect_escalation.js"

const {win, doc, poll} = env

const CONNECTING = 0
const OPEN = 1
const CLOSING = 2
const CLOSED = 3

const TOPIC = "lv:phx-test"

// Silence is dropped one deadline plus the short last turn after it began.
const DROP_AFTER = WAKE_PROBE_DEADLINE_MS + WAKE_PROBE_GRACE_MS

// A websocket with the server behind it: it answers heartbeats and joins
// unless `mute` (dead but still reported open: nothing comes back, and no
// close is ever reported for it).
class FakeWebSocket {
  static made = []
  constructor(url) {
    this.url = url
    this.readyState = CONNECTING
    this.bufferedAmount = 0
    this.mute = false
    this.sent = [] // every frame the client sent, decoded
    this.closeCalls = 0
    FakeWebSocket.made.push(this)
  }
  send(data) {
    const [joinRef, ref, topic, event] = JSON.parse(data)
    this.sent.push({ref, topic, event})
    const answer = (topic === "phoenix" && event === "heartbeat") || event === "phx_join"
    if (!answer) return
    setTimeout(() => {
      if (this.readyState === OPEN && !this.mute) this.onmessage({data: JSON.stringify([joinRef, ref, topic, "phx_reply", {status: "ok", response: {}}])})
    }, 1)
  }
  // Something the server sends by itself.
  serverSends(topic, event, payload = {}) {
    this.onmessage({data: JSON.stringify([null, null, topic, event, payload])})
  }
  accept() {
    this.readyState = OPEN
    this.onopen()
  }
  close(code) {
    this.closeCalls += 1
    if (this.readyState >= CLOSING) return
    const neverOpened = this.readyState === CONNECTING
    this.readyState = CLOSING
    setTimeout(() => {
      this.readyState = CLOSED
      if (neverOpened) this.onerror({type: "error"})
      this.onclose({code: neverOpened ? 1006 : code || 1005})
    }, 1)
  }
  heartbeats() {
    return this.sent.filter((f) => f.topic === "phoenix" && f.event === "heartbeat")
  }
  joins() {
    return this.sent.filter((f) => f.event === "phx_join")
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

describe("the wake probe with the real Phoenix Socket", () => {
  let socket, channel, started, held, busy, nav, results, deadDrops, chanErrors, socketCloses, socketErrors, reconnectNow, probe

  const whats = () => results.map(([what, info]) => (info.why ? `${what}:${info.why}` : what))

  // A page whose websocket worked, with one joined channel, and with
  // reconnect_now and the probe installed and wired to each other.
  function page(probeOpts = {}) {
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
    socket.onClose((e) => socketCloses.push(e && e.code))
    socket.onError(() => socketErrors.push(Date.now()))
    reconnectNow = installReconnectNow({
      socket: () => socket,
      win,
      doc,
      isHeld: () => held,
      WebSocketClass: FakeWebSocket,
      onConnectedWake: (reason) => probe.probe(reason),
      onDeadDrop: (reason) => deadDrops.push({reason, connected: socket.isConnected(), chanErrorsSoFar: chanErrors.length}),
    })
    probe = createWakeProbe({
      socket: () => socket,
      drop: (reason, conn) => reconnectNow.dropDead(reason, conn),
      doc,
      nav,
      isHeld: () => held,
      isBusy: () => busy,
      onResult: (what, info) => results.push([what, info]),
      ...probeOpts,
    })
    socket.connect()
    socket.conn.accept()
    channel = socket.channel(TOPIC, {})
    channel.onError(() => chanErrors.push({at: Date.now(), connected: socket.isConnected()}))
    channel.join()
    vi.advanceTimersByTime(50)
    expect(socket.primaryPassedHealthCheck).toBe(true)
    expect(channel.isJoined()).toBe(true)
    expect(started).toEqual(["ws"])
    started.length = 0
  }

  function hide() {
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
  }

  function wake(order = ["visibilitychange", "resume", "online"], {hiddenUntilVisible = false} = {}) {
    if (!hiddenUntilVisible) doc.visibilityState = "visible"
    for (const type of order) {
      if (type === "visibilitychange") doc.visibilityState = "visible"
      fire(type)
    }
  }

  // The network path changed while the page was away: the old websocket is
  // dead, still says open, and never reports a close.
  function awayWithPathChange(ms = 10_000) {
    hide()
    socket.conn.mute = true
    vi.advanceTimersByTime(ms)
    expect(socket.isConnected()).toBe(true)
  }

  // Let `ms` pass; the server accepts a new websocket 20 ms after it started.
  function settle(ms = 6000) {
    for (let i = 0; i < ms / 20; i++) {
      vi.advanceTimersByTime(20)
      const conn = socket.conn
      if (conn instanceof FakeWebSocket && conn.readyState === CONNECTING) conn.accept()
    }
  }

  const probeFrames = (conn) => conn.heartbeats().length

  beforeEach(() => {
    vi.useFakeTimers({now: 0})
    win.reset()
    doc.reset()
    doc.visibilityState = "visible"
    poll.reset()
    FakeWebSocket.made = []
    started = []
    held = false
    busy = false
    nav = {onLine: true}
    results = []
    deadDrops = []
    chanErrors = []
    socketCloses = []
    socketErrors = []
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  describe("dead but open (the network path changed)", () => {
    it("reconnects after the deadline, not before, without waiting for Phoenix's heartbeat", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      const wokeAt = Date.now()
      wake()
      vi.advanceTimersByTime(DROP_AFTER - 1)
      expect(probeFrames(old) - before).toBe(1) // the one heartbeat
      expect(started).toEqual([])
      expect(socket.conn).toBe(old)
      vi.advanceTimersByTime(2)
      expect(started).toEqual(["ws"])
      expect(socket.conn).not.toBe(old)
      expect(old.closeCalls).toBe(1)
      expect(Date.now() - wokeAt).toBeLessThanOrEqual(DROP_AFTER + 1)
      settle()
      expect(started).toEqual(["ws"])
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
      expect(whats()).toEqual(["sent", "dropped"])
    })

    it.each(ORDERS)("%s, %s, %s: ONE probe frame and ONE reconnect, on the websocket", (...order) => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      wake(order)
      settle()
      expect(probeFrames(old) - before).toBe(1)
      expect(started).toEqual(["ws"])
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
      expect(whats().filter((w) => w === "dropped")).toEqual(["dropped"])
    })

    it.each(ORDERS)("%s, %s, %s with the page hidden until visibilitychange: one probe frame, one reconnect", (...order) => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      wake(order, {hiddenUntilVisible: true})
      settle()
      expect(probeFrames(old) - before).toBe(1)
      expect(started).toEqual(["ws"])
      expect(socket.isConnected()).toBe(true)
    })

    it("the three events in three separate tasks, 40 ms apart: still one probe frame and one reconnect", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      doc.visibilityState = "visible"
      fire("resume")
      vi.advanceTimersByTime(40)
      fire("visibilitychange")
      vi.advanceTimersByTime(40)
      fire("online")
      settle()
      expect(probeFrames(old) - before).toBe(1)
      expect(started).toEqual(["ws"])
    })

    it("the channels are errored AFTER the conn is detached, exactly once, and rejoin on the new open", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      wake()
      vi.advanceTimersByTime(DROP_AFTER + 1)
      // Errored once, at a moment the socket no longer said connected: for
      // LiveView that is a client-side loss, not a crashed view.
      expect(chanErrors.length).toBe(1)
      expect(chanErrors[0].connected).toBe(false)
      expect(channel.isErrored()).toBe(true)
      // The hook for the page's own bookkeeping came before the channels heard.
      expect(deadDrops).toEqual([{reason: "visible", connected: false, chanErrorsSoFar: 0}])
      const fresh = socket.conn
      expect(fresh).not.toBe(old)
      expect(fresh.joins()).toEqual([])
      fresh.accept()
      vi.advanceTimersByTime(50)
      expect(fresh.joins().map((f) => f.topic)).toEqual([TOPIC])
      expect(channel.isJoined()).toBe(true)
      // Nothing more was sent on the dead conn, and Phoenix heard no close
      // and no error of it.
      expect(old.joins().length).toBe(1)
      expect(socketCloses).toEqual([])
      expect(socketErrors).toEqual([])
      vi.advanceTimersByTime(20_000)
      expect(chanErrors.length).toBe(1)
      expect(started).toEqual(["ws"])
    })

    it("a late reply on the dead conn after the drop is ignored: no second drop, the new connection stays", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      wake()
      vi.advanceTimersByTime(DROP_AFTER + 1)
      const fresh = socket.conn
      fresh.accept()
      vi.advanceTimersByTime(50)
      const probeRef = old.heartbeats().at(-1).ref
      old.onmessage({data: JSON.stringify([null, probeRef, "phoenix", "phx_reply", {status: "ok", response: {}}])})
      fresh.onmessage({data: JSON.stringify([null, probeRef, "phoenix", "phx_reply", {status: "ok", response: {}}])})
      vi.advanceTimersByTime(20_000)
      expect(started).toEqual(["ws"])
      expect(socket.conn).toBe(fresh)
      expect(socket.isConnected()).toBe(true)
      expect(chanErrors.length).toBe(1)
    })
  })

  describe("Phoenix's own heartbeat timers after a drop", () => {
    // The regular heartbeat goes out 30 s after the open and its timeout is
    // due 30 s after that. Both timers belong to the dead conn.
    it("an old heartbeat TIMEOUT that comes due while the new connection is opening does not tear it down", () => {
      page()
      socket.conn.mute = true
      vi.advanceTimersByTime(50_000 - Date.now())
      expect(socket.pendingHeartbeatRef).not.toBe(null) // sent at 30 s, unanswered; timeout due at 60 s
      hide()
      vi.advanceTimersByTime(58_400 - Date.now())
      wake(["visibilitychange"])
      vi.advanceTimersByTime(DROP_AFTER + 1) // dropped at about 59.9 s
      const fresh = socket.conn
      expect(started).toEqual(["ws"])
      expect(fresh.readyState).toBe(CONNECTING)
      expect(socket.pendingHeartbeatRef).toBe(null)
      vi.advanceTimersByTime(60_100 - Date.now()) // the old timeout's time has passed
      expect(socket.conn).toBe(fresh)
      expect(fresh.closeCalls).toBe(0)
      expect(fresh.readyState).toBe(CONNECTING)
      fresh.accept()
      vi.advanceTimersByTime(20_000)
      expect(started).toEqual(["ws"])
      expect(socket.conn).toBe(fresh)
      expect(socket.isConnected()).toBe(true)
      expect(chanErrors.length).toBe(1)
    })

    it("no old heartbeat TIMER is left: none fires while the new connection is opening, and pendingHeartbeatRef is null", () => {
      page()
      hide()
      socket.conn.mute = true
      vi.advanceTimersByTime(28_400 - Date.now())
      wake(["visibilitychange"])
      vi.advanceTimersByTime(DROP_AFTER + 1) // dropped at about 29.9 s; the old heartbeat was due at 30 s
      const fresh = socket.conn
      const sendHeartbeat = vi.spyOn(socket, "sendHeartbeat")
      expect(socket.pendingHeartbeatRef).toBe(null)
      vi.advanceTimersByTime(30_100 - Date.now())
      expect(sendHeartbeat).not.toHaveBeenCalled()
      expect(socket.pendingHeartbeatRef).toBe(null)
      expect(socket.conn).toBe(fresh)
      fresh.accept()
      vi.advanceTimersByTime(50)
      // On the wire of the new connection: Phoenix's one health-check ping
      // and the rejoin, no stray heartbeat from the old timer.
      expect(fresh.heartbeats().length).toBe(1)
      expect(socket.isConnected()).toBe(true)
    })
  })

  describe("healthy socket", () => {
    it.each(ORDERS)("%s, %s, %s: one small message, no reconnect, no channel error, no rejoin", (...order) => {
      page()
      hide()
      vi.advanceTimersByTime(5000)
      const conn = socket.conn
      const before = probeFrames(conn)
      wake(order)
      vi.advanceTimersByTime(6000)
      expect(probeFrames(conn) - before).toBe(1)
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
      expect(conn.closeCalls).toBe(0)
      expect(chanErrors).toEqual([])
      expect(channel.isJoined()).toBe(true)
      expect(conn.joins().length).toBe(1)
      expect(deadDrops).toEqual([])
      expect(whats()).toContain("alive")
      expect(whats()).not.toContain("dropped")
    })

    it("the three events in three separate tasks, 40 ms apart, each after the last was answered: still one small message", () => {
      page()
      hide()
      vi.advanceTimersByTime(5000)
      const conn = socket.conn
      const before = probeFrames(conn)
      doc.visibilityState = "visible"
      fire("visibilitychange")
      vi.advanceTimersByTime(40)
      fire("resume")
      vi.advanceTimersByTime(40)
      fire("online")
      vi.advanceTimersByTime(500)
      expect(probeFrames(conn) - before).toBe(1)
      expect(started).toEqual([])
      expect(whats()).toEqual(["sent", "alive", "skipped:recent", "skipped:recent"])
    })

    it("Phoenix's regular heartbeat keeps running untouched: sent at 30 s, answered, and the connection is still there at 70 s", () => {
      page()
      const conn = socket.conn
      hide()
      vi.advanceTimersByTime(5000)
      wake()
      vi.advanceTimersByTime(1000)
      const afterProbe = probeFrames(conn)
      expect(socket.pendingHeartbeatRef).toBe(null)
      vi.advanceTimersByTime(30_010 - Date.now())
      expect(probeFrames(conn) - afterProbe).toBe(1)
      expect(socket.pendingHeartbeatRef).toBe(null) // answered
      vi.advanceTimersByTime(70_000 - Date.now())
      expect(socket.conn).toBe(conn)
      expect(socket.isConnected()).toBe(true)
      expect(started).toEqual([])
      expect(chanErrors).toEqual([])
    })

    it("a wake while Phoenix's own heartbeat is waiting for its reply does not disturb it", () => {
      page()
      const conn = socket.conn
      vi.advanceTimersByTime(30_000 - Date.now()) // the regular heartbeat is sent; its reply comes 1 ms later
      const pending = socket.pendingHeartbeatRef
      expect(pending).not.toBe(null)
      fire("online") // page visible: the look runs at once
      vi.advanceTimersByTime(0)
      expect(socket.pendingHeartbeatRef).toBe(pending)
      vi.advanceTimersByTime(5000)
      expect(socket.pendingHeartbeatRef).toBe(null)
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
    })

    it("a connection opened by this very wake is not probed (it has just proved itself)", () => {
      page()
      hide()
      socket.conn.readyState = CLOSED
      socket.conn.onclose({code: 1006})
      vi.advanceTimersByTime(5000)
      started.length = 0
      wake(["visibilitychange"])
      settle(200)
      expect(started).toEqual(["ws"])
      const conn = socket.conn
      expect(socket.isConnected()).toBe(true)
      const before = probeFrames(conn)
      fire("online")
      vi.advanceTimersByTime(500)
      expect(probeFrames(conn) - before).toBe(0)
    })
  })

  describe("a message that is not the reply to the probe's own heartbeat", () => {
    it("an old message right after the wake, then silence: dropped one deadline after that message", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      wake()
      vi.advanceTimersByTime(30)
      // Arrived before the network changed, delivered to the page only now.
      old.serverSends(TOPIC, "diff", {})
      const heardAt = Date.now()
      vi.advanceTimersByTime(DROP_AFTER - 1)
      expect(started).toEqual([])
      expect(socket.conn).toBe(old)
      vi.advanceTimersByTime(2)
      expect(started).toEqual(["ws"])
      expect(Date.now() - heardAt).toBeLessThanOrEqual(DROP_AFTER + 1)
      expect(whats()).toEqual(["sent", "dropped"])
    })

    it("messages every second (a large page arriving) and the own reply after 5 s: not dropped, no channel error", () => {
      page()
      hide()
      vi.advanceTimersByTime(5000)
      const conn = socket.conn
      conn.mute = true // the reply waits behind the page
      wake()
      vi.advanceTimersByTime(1)
      const probeRef = conn.heartbeats().at(-1).ref
      for (let i = 0; i < 5; i++) {
        vi.advanceTimersByTime(1000)
        conn.serverSends(TOPIC, "diff", {})
      }
      expect(whats()).toEqual(["sent"])
      conn.onmessage({data: JSON.stringify([null, probeRef, "phoenix", "phx_reply", {status: "ok", response: {}}])})
      vi.advanceTimersByTime(20_000)
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
      expect(chanErrors).toEqual([])
      expect(whats()).toEqual(["sent", "alive"])
    })

    it("messages every second and never the own reply: gives up at the cap without dropping; Phoenix's own heartbeat is what is left", () => {
      page()
      hide()
      vi.advanceTimersByTime(1000)
      const conn = socket.conn
      conn.mute = true
      wake()
      for (let i = 0; i < 12; i++) {
        vi.advanceTimersByTime(1000)
        conn.serverSends(TOPIC, "diff", {})
      }
      expect(whats()).toEqual(["sent", "gave_up:cap"])
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
      expect(chanErrors).toEqual([])
      // The backstop: the regular heartbeat goes out at 30 s, is not
      // answered, and Phoenix's own timeout reconnects at 60 s.
      vi.advanceTimersByTime(62_000 - Date.now())
      expect(chanErrors.length).toBe(1)
    })
  })

  describe("the page goes into the background again during the probe", () => {
    it("the probe is cancelled; the next wake probes again, and only THAT probe's deadline can drop", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      wake()
      vi.advanceTimersByTime(200)
      hide()
      vi.advanceTimersByTime(5000) // the first probe's deadline is long past
      expect(started).toEqual([])
      expect(socket.conn).toBe(old)
      wake()
      vi.advanceTimersByTime(DROP_AFTER - 1)
      expect(probeFrames(old) - before).toBe(2)
      expect(started).toEqual([])
      vi.advanceTimersByTime(2)
      expect(started).toEqual(["ws"])
      settle()
      expect(started).toEqual(["ws"])
      expect(whats()).toEqual(["sent", "cancelled:hidden", "sent", "dropped"])
    })

    it("a living connection whose first probe was cut short by the background is NOT dropped", () => {
      page()
      hide()
      vi.advanceTimersByTime(5000)
      const conn = socket.conn
      conn.mute = true // slow: no answer in the 200 ms before the page is hidden again
      wake()
      vi.advanceTimersByTime(200)
      hide()
      conn.mute = false
      vi.advanceTimersByTime(5000)
      wake()
      vi.advanceTimersByTime(10_000)
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
      expect(chanErrors).toEqual([])
      expect(whats()).toEqual(["sent", "cancelled:hidden", "sent", "alive"])
    })
  })

  describe("a deadline timer that fires late", () => {
    it("the clock jumped 10 s while the probe waited (page frozen, no event): probe again, do not drop", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      wake()
      vi.advanceTimersByTime(100)
      vi.setSystemTime(Date.now() + 10_000) // the timers stood still
      vi.advanceTimersByTime(WAKE_PROBE_DEADLINE_MS) // the first deadline fires, 10 s late by the clock
      expect(started).toEqual([])
      expect(socket.conn).toBe(old)
      expect(chanErrors).toEqual([])
      expect(probeFrames(old) - before).toBe(2)
      expect(whats()).toEqual(["sent", "again", "sent"])
      // The second probe runs on time and decides.
      vi.advanceTimersByTime(DROP_AFTER + 1)
      expect(started).toEqual(["ws"])
    })

    it("the same with a living connection: the second probe is answered and nothing is dropped", () => {
      page()
      hide()
      vi.advanceTimersByTime(5000)
      const conn = socket.conn
      conn.mute = true
      wake()
      vi.advanceTimersByTime(100)
      vi.setSystemTime(Date.now() + 10_000)
      conn.mute = false
      vi.advanceTimersByTime(10_000)
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
      expect(chanErrors).toEqual([])
    })
  })

  describe("what it skips", () => {
    it("ANY running upload (no reload held): no probe frame and no drop of the dead-looking conn", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      busy = true
      wake()
      vi.advanceTimersByTime(5000)
      expect(probeFrames(old) - before).toBe(0)
      expect(started).toEqual([])
      expect(socket.conn).toBe(old)
      expect(chanErrors).toEqual([])
    })

    it("an upload that starts during the probe: no drop at the deadline", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      wake()
      vi.advanceTimersByTime(500)
      busy = true
      vi.advanceTimersByTime(5000)
      expect(started).toEqual([])
      expect(socket.conn).toBe(old)
    })

    it("a held reload (busy upload): no probe frame, no drop", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      held = true
      wake()
      vi.advanceTimersByTime(5000)
      expect(probeFrames(old) - before).toBe(0)
      expect(started).toEqual([])
    })

    it("a reload that becomes held during the probe: dropDead itself refuses", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      held = true
      expect(reconnectNow.dropDead("visible", old)).toBe(false)
      expect(socket.conn).toBe(old)
      expect(chanErrors).toEqual([])
      expect(started).toEqual([])
    })

    it("navigator.onLine false: no probe frame, no drop", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      nav.onLine = false
      wake()
      vi.advanceTimersByTime(5000)
      expect(probeFrames(old) - before).toBe(0)
      expect(started).toEqual([])
    })

    it("`resume` and `online` while the page is hidden: no probe frame, however long", () => {
      page()
      awayWithPathChange()
      const old = socket.conn
      const before = probeFrames(old)
      fire("resume")
      fire("online")
      vi.advanceTimersByTime(5000)
      expect(probeFrames(old) - before).toBe(0)
      expect(started).toEqual([])
    })
  })

  describe("dropDead by itself", () => {
    it("does nothing for a conn that is not the socket's conn any more", () => {
      page()
      const conn = socket.conn
      expect(reconnectNow.dropDead("visible", {})).toBe(false)
      expect(socket.conn).toBe(conn)
      expect(chanErrors).toEqual([])
      expect(started).toEqual([])
    })

    it("does nothing after a deliberate disconnect", () => {
      page()
      socket.disconnect()
      vi.advanceTimersByTime(3000)
      started.length = 0
      chanErrors.length = 0
      expect(reconnectNow.dropDead("visible")).toBe(false)
      expect(started).toEqual([])
    })

    it("does nothing in the gap of a deliberate disconnect: closeWasClean is set at once, but the conn stays until its send buffer is empty", () => {
      page()
      const conn = socket.conn
      conn.bufferedAmount = 512 // something still to be sent
      socket.disconnect()
      vi.advanceTimersByTime(100)
      // The gap: the page asked to disconnect, the conn is still there and still open.
      expect(socket.closeWasClean).toBe(true)
      expect(socket.conn).toBe(conn)
      expect(socket.isConnected()).toBe(true)
      expect(reconnectNow.dropDead("visible", conn)).toBe(false)
      expect(socket.conn).toBe(conn)
      conn.bufferedAmount = 0
      vi.advanceTimersByTime(5000)
      expect(socket.conn).toBe(null)
      expect(started).toEqual([]) // nothing connected again, against the page's wish
    })

    it("does nothing when a Phoenix internal it needs is missing (a later client): Phoenix's own timeout is what is left", () => {
      page()
      const conn = socket.conn
      socket.clearHeartbeats = undefined
      expect(reconnectNow.dropDead("visible", conn)).toBe(false)
      expect(socket.conn).toBe(conn)
      expect(chanErrors).toEqual([])
    })
  })

  describe("what the reconnect indicator sees", () => {
    // The indicator's inputs as app.js wires them: socket.onClose and
    // socket.onError, and LiveView's `phx:page-loading-start` with kind
    // "error", which LiveView sends from a view's channel error with
    // errorKind "server" when the socket says connected at that moment (a
    // crashed view: app.js counts a failed attempt) and "client" when it
    // does not. The rejoin's `phx:page-loading-stop` is the recovery.
    function indicator() {
      const states = []
      let maxFailures = 0
      const escalation = createReconnectEscalation({onState: ({state, kind}) => states.push(kind ? `${state}:${kind}` : state)})
      const seen = () => (maxFailures = Math.max(maxFailures, escalation.getState().failures))
      const lost = () => ["pending", "reconnecting", "escalated"].includes(escalation.getState().state)
      socket.onClose(() => {
        if (socket.isConnected()) escalation.socketLost("client")
        else escalation.socketClosed("client")
        seen()
      })
      socket.onError(() => {
        escalation.socketLost("client")
        seen()
      })
      channel.onError(() => {
        if (socket.isConnected()) {
          escalation.socketLost("server")
          escalation.attemptFailed("server")
        } else {
          escalation.socketLost("client")
        }
        seen()
      })
      channel.joinPush.receive("ok", () => {
        if (lost() && socket.isConnected()) escalation.recovered({changed: false})
      })
      return {states, failures: () => maxFailures, escalation}
    }

    it("a probe-triggered drop that reconnects is ONE loss, no failed retry, and silent inside the quiet window", () => {
      page()
      const seen = indicator()
      awayWithPathChange()
      wake()
      vi.advanceTimersByTime(DROP_AFTER + 1)
      expect(seen.states).toEqual(["pending:client"])
      settle(1000)
      expect(channel.isJoined()).toBe(true)
      expect(seen.states).toEqual(["pending:client", "idle"])
      expect(seen.failures()).toBe(0)
      vi.advanceTimersByTime(20_000)
      expect(seen.states).toEqual(["pending:client", "idle"])
      seen.escalation.destroy()
    })

    it("a healthy wake is no loss at all", () => {
      page()
      const seen = indicator()
      hide()
      vi.advanceTimersByTime(5000)
      wake()
      vi.advanceTimersByTime(20_000)
      expect(seen.states).toEqual([])
      seen.escalation.destroy()
    })
  })

  describe("on the LongPoll transport", () => {
    // What Phoenix's connectWithFallback leaves behind after it gave up on
    // the websocket: the transport replaced, a poll connection open.
    function onLongPoll({memorized}) {
      page()
      socket.replaceTransport(LongPoll)
      if (memorized) socket.storeSession("phx:fallback:LongPoll", "true")
      socket.transportConnect()
      vi.advanceTimersByTime(50)
      expect(socket.transport).toBe(LongPoll)
      expect(socket.isConnected()).toBe(true)
      started.length = 0
      poll.posted.length = 0
      chanErrors.length = 0
    }
    const posted = () => poll.posted.filter((f) => f.topic === "phoenix" && f.event === "heartbeat").length

    it.each([{memorized: true}, {memorized: false}])("healthy ($memorized): the probe is one push, answered through the poll; no new connection and no switch of transport", (how) => {
      onLongPoll(how)
      const conn = socket.conn
      hide()
      vi.advanceTimersByTime(5000)
      wake()
      vi.advanceTimersByTime(6000)
      expect(posted()).toBe(1)
      expect(started).toEqual([])
      expect(socket.conn).toBe(conn)
      expect(socket.transport).toBe(LongPoll)
      expect(chanErrors).toEqual([])
      expect(whats()).toEqual(["sent", "alive"])
    })

    it("dead, fallback memorized (the websocket never worked here): one new connection, still on LongPoll", () => {
      onLongPoll({memorized: true})
      const conn = socket.conn
      hide()
      poll.dead = true
      vi.advanceTimersByTime(5000)
      expect(socket.isConnected()).toBe(true)
      wake()
      vi.advanceTimersByTime(DROP_AFTER + 5)
      expect(posted()).toBe(1)
      expect(started).toEqual(["longpoll"])
      expect(socket.conn).not.toBe(conn)
      expect(socket.transport).toBe(LongPoll)
      expect(chanErrors.length).toBe(1)
    })

    it("dead, after the websocket had worked: the drop goes through reconnect_now's path, which returns to the websocket as on any wake", () => {
      onLongPoll({memorized: false})
      hide()
      poll.dead = true
      vi.advanceTimersByTime(5000)
      wake()
      settle()
      expect(posted()).toBe(1)
      expect(started).toEqual(["ws"])
      expect(socket.transport).toBe(FakeWebSocket)
      expect(socket.isConnected()).toBe(true)
    })
  })

  it("other listeners on the three events still receive them", () => {
    const seen = []
    page()
    for (const type of ["visibilitychange", "resume"]) doc.addEventListener(type, () => seen.push(type))
    win.addEventListener("online", () => seen.push("online"))
    win.addEventListener("visibilitychange", () => seen.push("window:visibilitychange"))
    awayWithPathChange()
    seen.length = 0
    wake(["visibilitychange", "resume", "online"])
    expect(seen).toEqual(["visibilitychange", "window:visibilitychange", "resume", "online"])
  })

  it("not wired: reconnect_now installed without the probe leaves a dead-but-open socket alone, as before this stage", () => {
    const store = {}
    socket = new Socket("ws://app.test/live", {
      transport: FakeWebSocket,
      longPollFallbackMs: 2500,
      sessionStorage: {getItem: (k) => store[k] || null, setItem: (k, v) => (store[k] = v)},
    })
    installReconnectNow({socket: () => socket, win, doc, WebSocketClass: FakeWebSocket})
    socket.connect()
    const conn = socket.conn
    conn.accept()
    vi.advanceTimersByTime(50)
    hide()
    conn.mute = true
    vi.advanceTimersByTime(10_000)
    const before = conn.heartbeats().length
    wake()
    vi.advanceTimersByTime(5000)
    expect(conn.heartbeats().length).toBe(before)
    expect(socket.conn).toBe(conn)
  })
})
