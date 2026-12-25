import {describe, it, expect, beforeEach} from "vitest"
import {
  createWakeProbe,
  WAKE_PROBE_DEADLINE_MS,
  WAKE_PROBE_GRACE_MS,
  WAKE_PROBE_CAP_MS,
  WAKE_PROBE_LATE_MS,
  WAKE_PROBE_MIN_GAP_MS,
  WAKE_PROBE_MAX_AGAIN,
} from "../../js/lib/wake_probe.js"

/**
 * The wake probe by itself (task 01a2ab9f stage 4): a fake socket with the
 * public Socket parts the probe uses (isConnected, makeRef, push, onMessage,
 * off, and `conn` for identity), and a fake clock whose timers can be made to
 * fire late. `drop` is a counter here; the real drop, with the real Phoenix
 * package and reconnect_now.js, is in wake_probe_phoenix.test.js.
 */

// Silence is dropped one deadline plus the short last turn after it began.
const DROP_AFTER = WAKE_PROBE_DEADLINE_MS + WAKE_PROBE_GRACE_MS

function fakeClock() {
  let t = 0
  let seq = 0
  const timers = []
  const run = (limit, late) => {
    for (;;) {
      const due = timers.filter((x) => !x.cleared && x.at <= limit).sort((a, b) => a.at - b.at || a.seq - b.seq)[0]
      if (!due) break
      due.cleared = true
      if (!late) t = due.at
      due.fn()
    }
  }
  return {
    now: () => t,
    defer: (fn, ms) => {
      const timer = {fn, at: t + ms, seq: seq++, cleared: false}
      timers.push(timer)
      return timer
    },
    cancelDeferred: (timer) => {
      if (timer) timer.cleared = true
    },
    pending: () => timers.filter((x) => !x.cleared).length,
    advance(ms) {
      const end = t + ms
      run(end, false)
      t = end
    },
    // The page did not run for `ms` (frozen, or timers held in the
    // background): the clock jumps and what came due fires late, at the new
    // time.
    jump(ms) {
      t += ms
      run(t, true)
    },
  }
}

function fakeSocket() {
  let ref = 0
  let cb = 0
  const s = {
    conn: {name: "conn-1"},
    open: true,
    pushed: [],
    listeners: [],
    isConnected: () => s.open && !!s.conn,
    makeRef: () => String((ref += 1)),
    push: (frame) => s.pushed.push(frame),
    onMessage(fn) {
      const id = `m${(cb += 1)}`
      s.listeners.push([id, fn])
      return id
    },
    off(ids) {
      s.listeners = s.listeners.filter(([id]) => !ids.includes(id))
    },
    // A message from the server, whatever it is.
    receive(msg) {
      s.listeners.slice().forEach(([, fn]) => fn(msg))
    },
  }
  return s
}

function fakeDoc() {
  const listeners = {}
  return {
    visibilityState: "visible",
    addEventListener: (t, fn) => (listeners[t] ||= []).push(fn),
    removeEventListener: (t, fn) => {
      listeners[t] = (listeners[t] || []).filter((f) => f !== fn)
    },
    count: (t) => (listeners[t] || []).length,
    fire: (t) => (listeners[t] || []).slice().forEach((fn) => fn({type: t})),
  }
}

describe("wake_probe", () => {
  let socket, doc, nav, clock, drops, results, held, busy, api

  const heartbeats = () => socket.pushed.filter((f) => f.topic === "phoenix" && f.event === "heartbeat")
  const whats = () => results.map(([what, info]) => (info.why ? `${what}:${info.why}` : what))
  const reply = (frame) => socket.receive({topic: "phoenix", event: "phx_reply", ref: frame.ref, payload: {status: "ok"}})

  function hide() {
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
  }
  function show() {
    doc.visibilityState = "visible"
    doc.fire("visibilitychange")
  }

  function install(opts = {}) {
    api = createWakeProbe({
      socket: () => socket,
      drop: (reason, conn) => {
        drops.push({reason, conn, at: clock.now()})
        return reason
      },
      doc,
      nav,
      now: clock.now,
      defer: clock.defer,
      cancelDeferred: clock.cancelDeferred,
      isHeld: () => held,
      isBusy: () => busy,
      onResult: (what, info) => results.push([what, info]),
      ...opts,
    })
  }

  beforeEach(() => {
    socket = fakeSocket()
    doc = fakeDoc()
    nav = {onLine: true}
    clock = fakeClock()
    drops = []
    results = []
    held = false
    busy = false
    install()
  })

  it("the deadline starts at 1500 ms, the last turn is 50 ms, the cap 10 s; in plain milliseconds: nothing at 1549, dropped at 1550", () => {
    expect(WAKE_PROBE_DEADLINE_MS).toBe(1500)
    expect(WAKE_PROBE_GRACE_MS).toBe(50)
    expect(WAKE_PROBE_CAP_MS).toBe(10_000)
    api.probe("visible")
    clock.advance(1549)
    expect(drops).toEqual([])
    clock.advance(1)
    expect(drops.length).toBe(1)
  })

  it("sends one heartbeat with a ref of its own on topic phoenix", () => {
    expect(api.probe("visible")).toBe(true)
    expect(socket.pushed).toEqual([{topic: "phoenix", event: "heartbeat", payload: {}, ref: "1"}])
    expect(api.inFlight()).toBe(true)
  })

  it("silence until the deadline: the conn that was probed is handed to drop, once, with the reason", () => {
    const conn = socket.conn
    api.probe("resume")
    clock.advance(DROP_AFTER)
    expect(drops).toEqual([{reason: "resume", conn, at: DROP_AFTER}])
    expect(whats()).toEqual(["sent", "dropped"])
    expect(api.inFlight()).toBe(false)
    clock.advance(60_000)
    expect(drops.length).toBe(1)
    expect(heartbeats().length).toBe(1)
  })

  it("the reply inside the deadline: nothing is dropped, the timer and the listener are gone", () => {
    api.probe("visible")
    clock.advance(40)
    reply(heartbeats()[0])
    expect(api.inFlight()).toBe(false)
    expect(clock.pending()).toBe(0)
    expect(socket.listeners).toEqual([])
    clock.advance(60_000)
    expect(drops).toEqual([])
    expect(whats()).toEqual(["sent", "alive"])
    expect(results[1][1].ms).toBe(40)
  })

  describe("a message that is not the reply to the probe's own heartbeat", () => {
    const other = () => socket.receive({topic: "lv:phx-1", event: "diff", ref: null, payload: {}})

    it("an old message right after the wake, then silence: dropped one deadline after that message", () => {
      api.probe("visible")
      clock.advance(30)
      other() // had arrived before the network changed, delivered now
      expect(api.inFlight()).toBe(true)
      clock.advance(DROP_AFTER - 1)
      expect(drops).toEqual([])
      clock.advance(1)
      expect(drops.length).toBe(1)
      expect(drops[0].at).toBe(30 + DROP_AFTER)
      expect(whats()).toEqual(["sent", "dropped"])
    })

    it("messages every second and the own reply after 5 s: not dropped", () => {
      api.probe("visible")
      for (let i = 0; i < 5; i++) {
        clock.advance(1000)
        other()
      }
      expect(api.inFlight()).toBe(true)
      reply(heartbeats()[0])
      clock.advance(60_000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "alive"])
      expect(results[1][1].ms).toBe(5000)
    })

    it("messages every second and never the own reply: at the cap (10 s) it gives up WITHOUT dropping and does nothing more", () => {
      api.probe("visible")
      for (let i = 0; i < 9; i++) {
        clock.advance(1000)
        other()
      }
      expect(api.inFlight()).toBe(true)
      clock.advance(1000)
      other() // 10 s after the heartbeat
      expect(api.inFlight()).toBe(false)
      expect(clock.pending()).toBe(0)
      expect(socket.listeners).toEqual([])
      clock.advance(120_000)
      expect(drops).toEqual([])
      expect(heartbeats().length).toBe(1)
      expect(whats()).toEqual(["sent", "gave_up:cap"])
    })

    it("the last message shortly before the cap, then silence: the deadline falls past the cap, so it gives up without dropping", () => {
      api.probe("visible")
      for (let i = 0; i < 9; i++) {
        clock.advance(1000)
        other()
      }
      clock.advance(120_000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "gave_up:cap"])
    })

    it("the adjustable cap: with capMs 3000 the same traffic gives up at 3 s", () => {
      api.dispose()
      install({capMs: 3000})
      api.probe("visible")
      for (let i = 0; i < 3; i++) {
        clock.advance(1000)
        other()
      }
      expect(api.inFlight()).toBe(false)
      expect(drops).toEqual([])
    })

    it("a reply to somebody else's ref, also on topic phoenix, only extends", () => {
      api.probe("visible")
      clock.advance(1000)
      socket.receive({topic: "phoenix", event: "phx_reply", ref: "999", payload: {status: "ok"}})
      clock.advance(DROP_AFTER - 1)
      expect(drops).toEqual([])
      clock.advance(1)
      expect(drops.length).toBe(1)
    })
  })

  describe("the reply arrives while the page is busy", () => {
    it("the timer runs first, under 250 ms late, and the reply that was waiting behind it comes in the short last turn: no drop", () => {
      api.probe("visible")
      // Busy for 1600 ms: the deadline timer fires 100 ms late, and the reply
      // is still queued behind it.
      clock.jump(WAKE_PROBE_DEADLINE_MS + 100)
      expect(drops).toEqual([])
      expect(api.inFlight()).toBe(true)
      expect(socket.listeners.length).toBe(1) // still listening
      reply(heartbeats()[0])
      clock.advance(60_000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "alive"])
    })

    it("another message in the short last turn starts a full deadline again", () => {
      api.probe("visible")
      clock.advance(WAKE_PROBE_DEADLINE_MS + 10)
      socket.receive({topic: "lv:phx-1", event: "diff", ref: null, payload: {}})
      clock.advance(DROP_AFTER - 1)
      expect(drops).toEqual([])
      clock.advance(1)
      expect(drops.length).toBe(1)
    })

    it("nothing in the short last turn: dropped at its end", () => {
      api.probe("visible")
      clock.advance(WAKE_PROBE_DEADLINE_MS)
      expect(drops).toEqual([])
      expect(api.inFlight()).toBe(true)
      clock.advance(WAKE_PROBE_GRACE_MS)
      expect(drops.length).toBe(1)
    })
  })

  it("the adjustable deadline: a reply at 1900 ms saves the connection with deadlineMs 2000 and not with 1500", () => {
    api.dispose()
    install({deadlineMs: 2000})
    api.probe("visible")
    clock.advance(1900)
    reply(heartbeats()[0])
    clock.advance(5000)
    expect(drops).toEqual([])
  })

  it("a reply that comes after the deadline changes nothing: one drop, no second one", () => {
    api.probe("visible")
    clock.advance(DROP_AFTER)
    expect(drops.length).toBe(1)
    reply(heartbeats()[0])
    socket.receive({topic: "lv:phx-1", event: "diff", ref: null, payload: {}})
    clock.advance(60_000)
    expect(drops.length).toBe(1)
    expect(whats()).toEqual(["sent", "dropped"])
  })

  describe("the page goes into the background during the probe", () => {
    it("the probe is cancelled: no drop, however long the page stays hidden and however late its timer would fire", () => {
      api.probe("visible")
      clock.advance(200)
      hide()
      expect(api.inFlight()).toBe(false)
      expect(clock.pending()).toBe(0)
      expect(socket.listeners).toEqual([])
      clock.jump(120_000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "cancelled:hidden"])
    })

    it("the next wake probes AGAIN and does not drop: only that probe's own deadline counts", () => {
      api.probe("visible")
      clock.advance(200)
      hide()
      clock.jump(5000)
      show()
      // The old probe's deadline (1500 after the first wake) is long past.
      expect(drops).toEqual([])
      expect(api.probe("visible")).toBe(true)
      expect(heartbeats().length).toBe(2)
      expect(drops).toEqual([])
      clock.advance(DROP_AFTER - 1)
      expect(drops).toEqual([])
      clock.advance(1)
      expect(drops.length).toBe(1)
      expect(drops[0].at).toBe(200 + 5000 + DROP_AFTER)
    })

    it("the next wake's probe is answered: the living connection is kept", () => {
      api.probe("visible")
      clock.advance(200)
      hide()
      clock.jump(5000)
      show()
      api.probe("visible")
      clock.advance(30)
      reply(heartbeats()[1])
      clock.advance(60_000)
      expect(drops).toEqual([])
    })

    it("a page that is hidden when the deadline comes (no event was seen) is not dropped either", () => {
      api.probe("visible")
      doc.visibilityState = "hidden" // no visibilitychange delivered
      clock.advance(WAKE_PROBE_DEADLINE_MS)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "cancelled:hidden"])
    })
  })

  describe("a deadline timer that fires late (the clock jumped)", () => {
    it("probes again instead of dropping", () => {
      api.probe("visible")
      clock.advance(100)
      // Frozen for 10 s with no visibilitychange: the timer fires 8.6 s late.
      clock.jump(10_000)
      expect(drops).toEqual([])
      expect(heartbeats().length).toBe(2)
      expect(whats()).toEqual(["sent", "again", "sent"])
      expect(api.inFlight()).toBe(true)
    })

    it("the second probe is the one that decides: answered, the connection stays", () => {
      api.probe("visible")
      clock.jump(10_000)
      clock.advance(50)
      reply(heartbeats()[1])
      clock.advance(60_000)
      expect(drops).toEqual([])
    })

    it("the second probe is the one that decides: silent and on time, the connection is dropped", () => {
      api.probe("visible")
      clock.jump(10_000)
      clock.advance(DROP_AFTER)
      expect(drops.length).toBe(1)
      expect(drops[0].at).toBe(10_000 + DROP_AFTER)
    })

    it("AT THE BOUNDARY: late by exactly lateMs still drops, 1 ms more probes again", () => {
      api.probe("visible")
      clock.jump(WAKE_PROBE_DEADLINE_MS + WAKE_PROBE_LATE_MS)
      clock.advance(WAKE_PROBE_GRACE_MS)
      expect(drops.length).toBe(1)

      socket = fakeSocket()
      drops = []
      api.dispose()
      install()
      api.probe("visible")
      clock.jump(WAKE_PROBE_DEADLINE_MS + WAKE_PROBE_LATE_MS + 1)
      expect(drops).toEqual([])
      expect(heartbeats().length).toBe(2)
    })

    it("late every time: after maxAgain more probes it gives up WITHOUT dropping", () => {
      api.probe("visible")
      for (let i = 0; i < WAKE_PROBE_MAX_AGAIN + 3; i++) clock.jump(10_000)
      expect(drops).toEqual([])
      expect(heartbeats().length).toBe(1 + WAKE_PROBE_MAX_AGAIN)
      expect(whats().at(-1)).toBe("gave_up:late")
      expect(api.inFlight()).toBe(false)
    })
  })

  describe("what it skips", () => {
    it("while a probe is in flight: a second call sends nothing", () => {
      api.probe("visible")
      expect(api.probe("resume")).toBe(false)
      expect(api.probe("online")).toBe(false)
      expect(heartbeats().length).toBe(1)
      clock.advance(DROP_AFTER)
      expect(drops.length).toBe(1)
    })

    it("within minGapMs of an answered probe (the next event of the same wake): no second heartbeat", () => {
      api.probe("visible")
      clock.advance(20)
      reply(heartbeats()[0])
      clock.advance(30)
      expect(api.probe("online")).toBe(false)
      clock.advance(WAKE_PROBE_MIN_GAP_MS - 31)
      expect(api.probe("online")).toBe(false)
      expect(heartbeats().length).toBe(1)
      clock.advance(1)
      expect(api.probe("online")).toBe(true)
      expect(heartbeats().length).toBe(2)
    })

    it("while the page is hidden", () => {
      doc.visibilityState = "hidden"
      expect(api.probe("resume")).toBe(false)
      expect(socket.pushed).toEqual([])
      expect(whats()).toEqual(["skipped:hidden"])
    })

    it("while navigator.onLine is false", () => {
      nav.onLine = false
      expect(api.probe("visible")).toBe(false)
      expect(socket.pushed).toEqual([])
      expect(whats()).toEqual(["skipped:offline"])
    })

    it("while reload_guard holds a reload for a busy upload (isHeld)", () => {
      held = true
      expect(api.probe("visible")).toBe(false)
      expect(socket.pushed).toEqual([])
      expect(whats()).toEqual(["skipped:held"])
    })

    it("while ANY upload is running (isBusy), also with no reload held", () => {
      busy = true
      expect(api.probe("visible")).toBe(false)
      expect(socket.pushed).toEqual([])
      expect(whats()).toEqual(["skipped:upload"])
    })

    it("a socket that is not connected: that is reconnect_now's case", () => {
      socket.open = false
      expect(api.probe("visible")).toBe(false)
      expect(socket.pushed).toEqual([])
    })

    it("no socket yet", () => {
      socket = null
      expect(api.probe("visible")).toBe(false)
    })
  })

  describe("what changed while the probe was in flight", () => {
    it("an upload started: no drop at the deadline", () => {
      api.probe("visible")
      clock.advance(500)
      busy = true
      clock.advance(5000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "skipped:upload"])
    })

    it("a reload became held: no drop at the deadline", () => {
      api.probe("visible")
      held = true
      clock.advance(5000)
      expect(drops).toEqual([])
    })

    it("the network went offline: no drop at the deadline", () => {
      api.probe("visible")
      nav.onLine = false
      clock.advance(5000)
      expect(drops).toEqual([])
    })

    it("the socket has another conn by now: no drop", () => {
      api.probe("visible")
      socket.conn = {name: "conn-2"}
      clock.advance(5000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "moot"])
    })

    it("the conn reported its close by itself: no drop, the normal path has it", () => {
      api.probe("visible")
      socket.open = false
      clock.advance(5000)
      expect(drops).toEqual([])
      expect(whats()).toEqual(["sent", "moot"])
    })
  })

  it("a drop that was refused is reported as refused", () => {
    api.dispose()
    install({drop: () => false})
    api.probe("visible")
    clock.advance(DROP_AFTER)
    expect(whats()).toEqual(["sent", "refused"])
  })

  it("an onResult that throws does not stop the probe", () => {
    api.dispose()
    install({
      onResult: () => {
        throw new Error("readout broke")
      },
    })
    api.probe("visible")
    clock.advance(DROP_AFTER)
    expect(drops.length).toBe(1)
  })

  it("dispose ends a probe in flight and removes the listener", () => {
    api.probe("visible")
    api.dispose()
    expect(doc.count("visibilitychange")).toBe(0)
    expect(socket.listeners).toEqual([])
    clock.advance(60_000)
    expect(drops).toEqual([])
  })
})
