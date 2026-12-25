import {describe, it, expect} from "vitest"
import {
  createWakeRecorder,
  installWakeTiming,
  aliveVerdict,
  noticeGoneMs,
  noticeShown,
  formatRow,
  formatRows,
  formatTries,
  formatNotice,
  formatOrd,
  formatVisAt,
  flagFromSearch,
  NAMESPACE,
  FLAG_KEY,
  ROWS_KEY,
  READOUT_ID,
  BOX_WAKES,
  SETTLE_MS,
  DEFAULT_META,
  boxText,
  readyToShow,
  serverDefault,
  wakeTimingEnabled,
  MAX_ROWS,
  MAX_ORD,
} from "../../js/lib/wake_timing.js"

/**
 * Wake timing recorder (task 01a2ab9f stage 1). The recorder is pure: the
 * clock and the store are passed in. The install tests use small fakes for
 * window, document and ClientState (this suite has no DOM environment).
 */

function clock(start = 1000) {
  const c = {t: start, wallBase: Date.UTC(2026, 0, 2, 3, 4, 5)}
  c.now = () => c.t
  c.wall = () => c.wallBase + c.t
  c.tick = (ms) => (c.t += ms)
  return c
}

function recorder(c, extra = {}) {
  const saved = []
  const r = createWakeRecorder({now: c.now, wall: c.wall, save: (rows) => saved.push(JSON.stringify(rows)), ...extra})
  return {r, saved}
}

describe("createWakeRecorder", () => {
  it("records the socket's claim and each step as ms after the wake", () => {
    const c = clock()
    const {r} = recorder(c)
    r.hidden()
    c.tick(4000)
    const row = r.begin("visible", {connected: false, state: "closed", transport: "ws", notice: "idle"})
    c.tick(12)
    r.attemptStarted("ws")
    c.tick(300)
    r.noticeChanged("reconnecting")
    c.tick(500)
    r.attemptEnded("opened")
    r.socketOpened("ws")
    c.tick(20)
    r.joinStarted()
    c.tick(900)
    r.pageJoined()
    c.tick(1500)
    r.noticeChanged("up_to_date")
    c.tick(1500)
    r.noticeChanged("idle")
    r.messageArrived()

    expect(row).toMatchObject({
      trigger: "visible",
      bg_ms: 4000,
      claimed: false,
      state: "closed",
      tr: "ws",
      tr_after: "ws",
      open_ms: 812,
      join_start_ms: 832,
      joined_ms: 1732,
      msg_ms: 4732,
      reloaded: false,
    })
    expect(row.tries).toEqual([{at_ms: 12, tr: "ws", end: "opened", end_ms: 812}])
    expect(row.notice).toEqual([
      {state: "reconnecting", at_ms: 312},
      {state: "up_to_date", at_ms: 3232},
      {state: "idle", at_ms: 4732},
    ])
    expect(noticeGoneMs(row)).toBe(4732)
  })

  it("keeps the FIRST time of each step", () => {
    const c = clock()
    const {r} = recorder(c)
    const row = r.begin("resume", {connected: true, state: "open"})
    c.tick(100)
    r.pageJoined()
    c.tick(100)
    r.pageJoined()
    expect(row.joined_ms).toBe(100)
  })

  it("merges a burst of events into one wake and names each trigger once", () => {
    const c = clock()
    const {r} = recorder(c)
    const first = r.begin("online", {connected: true, state: "open"})
    c.tick(30)
    expect(r.begin("resume", {connected: false, state: "closed"})).toBe(null)
    c.tick(30)
    expect(r.begin("visible")).toBe(null)
    expect(r.begin("resume")).toBe(null)
    expect(r.rows()).toHaveLength(1)
    expect(first.trigger).toBe("online+resume+visible")
    // The claim is the one read at the first event of the burst.
    expect(first.claimed).toBe(true)
    c.tick(1000)
    expect(r.begin("visible")).not.toBe(null)
    expect(r.rows()).toHaveLength(2)
  })

  it("keeps the wake events of a row in the order they arrived, each with its time after the first", () => {
    const c = clock()
    const {r} = recorder(c)
    const row = r.begin("resume", {connected: false, state: "closed"})
    c.tick(12)
    r.begin("visible")
    c.tick(28)
    r.begin("online")
    r.begin("resume") // a second resume is an arrival too
    expect(row.ord).toEqual([
      {ev: "resume", at_ms: 0},
      {ev: "visible", at_ms: 12},
      {ev: "online", at_ms: 40},
      {ev: "resume", at_ms: 40},
    ])
    expect(formatOrd(row)).toBe("ord=resume+0,vis+12,online+40,resume+40")
    for (let i = 0; i < 20; i++) r.begin("online")
    expect(row.ord).toHaveLength(MAX_ORD)

    c.tick(1000)
    const next = r.begin("visible")
    expect(next.ord).toEqual([{ev: "visible", at_ms: 0}])
  })

  it("notes for `resume` and `online` whether the page already reported visible when they came", () => {
    const c = clock()
    const {r} = recorder(c)
    const row = r.begin("resume", {visible: true}) // visible, and its visibilitychange not here yet
    c.tick(12)
    r.begin("visible", {visible: true})
    c.tick(5)
    r.begin("online", {visible: true})
    expect(row.ord).toEqual([
      {ev: "resume", at_ms: 0, vis: true},
      {ev: "visible", at_ms: 12},
      {ev: "online", at_ms: 17, vis: true},
    ])
    expect(formatVisAt(row)).toBe("vis@resume=yes vis@online=yes")
    expect(formatRow(row)).toContain(" ord=resume+0,vis+12,online+17 vis@resume=yes vis@online=yes net=no")

    c.tick(1000)
    const hidden = r.begin("resume", {visible: false}) // the usual case: still hidden
    c.tick(3)
    r.begin("visible", {visible: true})
    expect(formatVisAt(hidden)).toBe("vis@resume=no")

    c.tick(1000)
    const alone = r.begin("visible", {visible: true})
    expect(formatVisAt(alone)).toBe("")
    expect(formatRow(alone)).toContain(" ord=vis+0 net=no")
  })

  it("net is no until reconnect_now reports that its safety net was needed, and stays on that wake", () => {
    const c = clock()
    const {r, saved} = recorder(c)
    r.netFired() // no wake yet: nothing to mark
    const row = r.begin("resume", {connected: false, state: "closed"})
    expect(row.net).toBe(false)
    expect(formatRow(row)).toContain(" net=no")
    c.tick(1000)
    r.netFired()
    expect(row.net).toBe(true)
    expect(formatRow(row)).toContain(" net=yes")
    expect(JSON.parse(saved[saved.length - 1])[0].net).toBe(true)

    const next = r.begin("visible")
    expect(next.net).toBe(false)
  })

  it("ends a running attempt as replaced when the next one starts, and keeps an error over its close", () => {
    const c = clock()
    const {r} = recorder(c)
    const row = r.begin("visible", {connected: false, state: "closed", transport: "ws"})
    c.tick(5)
    r.attemptStarted("ws")
    c.tick(1000)
    r.attemptStarted("ws")
    c.tick(40)
    r.attemptEnded("error")
    r.attemptEnded("closed")
    c.tick(2500)
    r.attemptStarted("lp")
    c.tick(200)
    r.attemptEnded("opened")
    r.socketOpened("lp")
    expect(row.tries).toEqual([
      {at_ms: 5, tr: "ws", end: "replaced", end_ms: 1005},
      {at_ms: 1005, tr: "ws", end: "error", end_ms: 1045},
      {at_ms: 3545, tr: "lp", end: "opened", end_ms: 3745},
    ])
    expect(row.tr_after).toBe("lp")
    expect(formatTries(row.tries)).toBe("tries=3[ws@5>replaced@1005,ws@1005>error@1045,lp@3545>opened@3745]")
  })

  it("puts a late ping reply on the wake it was sent for, not on the next one", () => {
    const c = clock()
    const {r} = recorder(c)
    const first = r.begin("visible", {connected: true, state: "open"})
    c.tick(5000)
    const second = r.begin("visible", {connected: true, state: "open"})
    r.pingReplied(first, 5000)
    expect(first.ping_ms).toBe(5000)
    expect(second.ping_ms).toBe(null)
  })

  it("stops filling a row after the window", () => {
    const c = clock()
    const {r} = recorder(c, {windowMs: 1000})
    const row = r.begin("visible", {connected: true, state: "open"})
    c.tick(1001)
    r.socketOpened("ws")
    r.pageJoined()
    r.noticeChanged("reconnecting")
    r.attemptStarted("ws")
    expect(row.open_ms).toBe(null)
    expect(row.joined_ms).toBe(null)
    expect(row.notice).toEqual([])
    expect(row.tries).toEqual([])
  })

  it("marks the last wake as reloaded when a fresh document follows it", () => {
    const c = clock()
    let stored = []
    const store = {load: () => stored, save: (rows) => (stored = JSON.parse(JSON.stringify(rows)))}
    const r1 = createWakeRecorder({now: c.now, wall: c.wall, ...store})
    r1.begin("visible", {connected: false, state: "closed"})
    c.tick(2500)
    // A new page: a new recorder over the same store.
    const r2 = createWakeRecorder({now: c.now, wall: c.wall, ...store})
    r2.documentLoaded({navType: "reload"})
    const rows = r2.rows()
    expect(rows[0].reloaded).toBe(true)
    expect(rows[1]).toMatchObject({trigger: "document", nav: "reload", after_wake_ms: 2500})
  })

  it("does not blame an old wake for a page load long after it", () => {
    const c = clock()
    const {r} = recorder(c)
    r.begin("visible", {connected: true, state: "open"})
    c.tick(200000)
    r.documentLoaded({navType: "navigate"})
    expect(r.rows()[0].reloaded).toBe(false)
    expect(r.rows()[1].after_wake_ms).toBe(null)
  })

  it("keeps at most MAX_ROWS rows and saves on every change", () => {
    const c = clock()
    const {r, saved} = recorder(c)
    for (let i = 0; i < MAX_ROWS + 5; i++) {
      r.begin("visible", {connected: true, state: "open"})
      c.tick(2000)
    }
    expect(r.rows()).toHaveLength(MAX_ROWS)
    expect(JSON.parse(saved[saved.length - 1])).toHaveLength(MAX_ROWS)
  })

  it("stores only times, booleans and fixed words", () => {
    const c = clock()
    const {r, saved} = recorder(c)
    r.begin("visible", {connected: true, state: "open", transport: "ws", notice: "idle"})
    r.attemptStarted("ws")
    r.attemptEnded("opened")
    r.socketOpened("ws")
    r.noticeChanged("reconnecting")
    const row = JSON.parse(saved[saved.length - 1])[0]
    const words = new Set(["visible", "open", "ws", "idle", "opened", "reconnecting"])
    const check = (v) => {
      if (v === null || typeof v === "number" || typeof v === "boolean") return
      if (typeof v === "string") return expect(words.has(v)).toBe(true)
      if (Array.isArray(v)) return v.forEach(check)
      Object.values(v).forEach(check)
    }
    check(row)
  })
})

describe("aliveVerdict", () => {
  const base = {claimed: true, ping_ms: null, closed_ms: null, open_ms: null}
  it("is - when the socket did not claim to be open", () => {
    expect(aliveVerdict({...base, claimed: false})).toBe("-")
  })
  it("is yes when the ping came back over the socket that was open", () => {
    expect(aliveVerdict({...base, ping_ms: 40, ping_before_open: true})).toBe("yes")
  })
  it("is no when it claimed open and a close or a new open came first", () => {
    expect(aliveVerdict({...base, closed_ms: 31000})).toBe("no")
    expect(aliveVerdict({...base, open_ms: 31200})).toBe("no")
    expect(aliveVerdict({...base, open_ms: 300, ping_ms: 900, ping_before_open: false})).toBe("no")
  })
  it("is ? while nothing has happened yet", () => {
    expect(aliveVerdict(base)).toBe("?")
  })
})

describe("formatting for the on-phone readout", () => {
  const at = new Date(2026, 0, 2, 3, 4, 5).getTime()
  const row = {
    at,
    trigger: "visible+resume",
    bg_ms: 4200,
    claimed: false,
    state: "closed",
    tr: "ws",
    tr_after: "ws",
    ping_ms: null,
    closed_ms: null,
    tries: [{at_ms: 12, tr: "ws", end: "opened", end_ms: 812}],
    open_ms: 812,
    join_start_ms: 832,
    joined_ms: 1732,
    notice_at_wake: "idle",
    notice: [
      {state: "reconnecting", at_ms: 312},
      {state: "up_to_date", at_ms: 1740},
      {state: "idle", at_ms: 3240},
    ],
    msg_ms: null,
    reloaded: false,
    ord: [
      {ev: "visible", at_ms: 0},
      {ev: "resume", at_ms: 12},
    ],
    net: false,
  }

  it("formats a wake as two plain lines", () => {
    expect(formatRow(row)).toBe(
      "03:04:05 visible+resume bg=4s open=no(closed) alive=- ping=- closed=- tr=ws\n" +
        "  tries=1[ws@12>opened@812] sock=812 join=832..1732 notice=shown[recon@312>done@1740>off@3240] msg=- reload=no ord=vis+0,resume+12 net=no",
    )
  })

  it("shows a dead-but-open socket and a change of transport", () => {
    // A row stored before `ord` and `net` existed has neither.
    const dead = {...row, claimed: true, state: "open", closed_ms: 31000, tr_after: "lp", bg_ms: 122000, notice: [], reloaded: true, ord: undefined, net: undefined}
    expect(formatRow(dead)).toBe(
      "03:04:05 visible+resume bg=122s open=yes alive=no ping=- closed=31000 tr=ws>lp\n" +
        "  tries=1[ws@12>opened@812] sock=812 join=832..1732 notice=none msg=- reload=yes ord=- net=no",
    )
  })

  // Task 01a2ab9f stage 3: the row says whether a notice was on screen.
  it("says quiet when the loss stayed inside the quiet window, shown when a notice was on screen", () => {
    const quiet = {notice_at_wake: "idle", notice: [{state: "pending", at_ms: 3}, {state: "idle", at_ms: 704}]}
    expect(noticeShown(quiet)).toBe(false)
    expect(formatNotice(quiet)).toBe("notice=quiet[wait@3>off@704]")
    // The loss began while the page was hidden: still nothing on screen.
    const asleep = {notice_at_wake: "pending", notice: [{state: "idle", at_ms: 650}]}
    expect(noticeShown(asleep)).toBe(false)
    expect(formatNotice(asleep)).toBe("notice=quiet[wait>off@650]")
    const shown = {
      notice_at_wake: "idle",
      notice: [{state: "pending", at_ms: 3}, {state: "reconnecting", at_ms: 1503}, {state: "up_to_date", at_ms: 2100}, {state: "idle", at_ms: 3600}],
    }
    expect(noticeShown(shown)).toBe(true)
    expect(formatNotice(shown)).toBe("notice=shown[wait@3>recon@1503>done@2100>off@3600]")
    expect(noticeShown({notice_at_wake: "idle", notice: [{state: "escalated", at_ms: 10000}]})).toBe(true)
    expect(noticeShown({notice_at_wake: "up_to_date", notice: []})).toBe(true)
    expect(noticeShown({notice_at_wake: "idle", notice: []})).toBe(false)
    expect(formatNotice({notice_at_wake: "idle", notice: []})).toBe("notice=none")
    expect(noticeShown(null)).toBe(false)
  })

  it("shows a notice that was already up at the wake, and an attempt still running", () => {
    expect(formatNotice({notice_at_wake: "reconnecting", notice: [{state: "idle", at_ms: 900}]})).toBe("notice=shown[recon>off@900]")
    expect(formatTries([{at_ms: 3, tr: "ws", end: null, end_ms: null}])).toBe("tries=1[ws@3>?]")
    expect(formatTries([])).toBe("tries=0")
  })

  it("formats a page load row", () => {
    expect(formatRow({at, trigger: "document", nav: "reload", after_wake_ms: 2500})).toBe("03:04:05 page load (reload) 2500 ms after a wake")
    expect(formatRow({at, trigger: "document", nav: "navigate", after_wake_ms: null})).toBe("03:04:05 page load (navigate)")
  })

  it("shows the newest rows only", () => {
    const rows = [1, 2, 3, 4, 5, 6].map((i) => ({at: at + i * 1000, trigger: "document", nav: "navigate", after_wake_ms: null}))
    const out = formatRows(rows, 2).split("\n")
    expect(out).toEqual(["03:04:10 page load (navigate)", "03:04:11 page load (navigate)"])
  })
})

describe("flagFromSearch", () => {
  it("reads on and off, and nothing else", () => {
    expect(flagFromSearch("?wake_timing=on")).toBe(true)
    expect(flagFromSearch("?a=1&wake_timing=1&b=2")).toBe(true)
    expect(flagFromSearch("?wake_timing=off")).toBe(false)
    expect(flagFromSearch("?wake_timing=0")).toBe(false)
    expect(flagFromSearch("?wake_timing=yes")).toBe(null)
    expect(flagFromSearch("?xwake_timing=on")).toBe(null)
    expect(flagFromSearch("")).toBe(null)
  })
})

// ── install: fakes ──────────────────────────────────────────────────────────

function fakeState(initial = {}) {
  const m = new Map(Object.entries(initial))
  return {
    m,
    get: (ns, k, d = null) => (m.has(`${ns}:${k}`) ? m.get(`${ns}:${k}`) : d),
    set: (ns, k, v) => m.set(`${ns}:${k}`, JSON.parse(JSON.stringify(v))),
    remove: (ns, k) => m.delete(`${ns}:${k}`),
  }
}

function target() {
  const listeners = {}
  return {
    listeners,
    added: [],
    addEventListener(type, fn) {
      this.added.push(type)
      ;(listeners[type] = listeners[type] || []).push(fn)
    },
    removeEventListener(type, fn) {
      listeners[type] = (listeners[type] || []).filter((f) => f !== fn)
    },
    fire(type) {
      ;(listeners[type] || []).forEach((fn) => fn({type}))
    },
  }
}

function fakePage(search = "") {
  const c = clock()
  const body = {
    children: [],
    appendChild(el) {
      el.isConnected = true
      el.parentNode = body
      body.children.push(el)
    },
    removeChild(el) {
      body.children = body.children.filter((x) => x !== el)
      el.isConnected = false
    },
  }
  const doc = Object.assign(target(), {
    visibilityState: "visible",
    body,
    notice: "idle",
    created: 0,
    createElement: () => {
      doc.created += 1
      const el = {
        style: {},
        attrs: {},
        children: [],
        handlers: {},
        isConnected: false,
        textContent: "",
        setAttribute(k, v) { this.attrs[k] = v },
        addEventListener(type, fn) { this.handlers[type] = fn },
        appendChild(child) { child.parentNode = el; this.children.push(child) },
        click() { this.handlers.click && this.handlers.click({type: "click"}) },
      }
      return el
    },
    getElementById: (id) => (id === "connection-status" ? {getAttribute: () => doc.notice} : null),
    // The server's yes: <meta name="wake-timing-default" content="yes">.
    serverSaysYes: false,
    querySelector: (sel) => (sel === 'meta[name="wake-timing-default"]' && doc.serverSaysYes ? {getAttribute: () => "yes"} : null),
  })
  class FakeWS {}
  const win = Object.assign(target(), {
    location: {search},
    WebSocket: FakeWS,
    performance: {now: c.now, getEntriesByType: () => [{type: "navigate"}]},
  })
  const socket = {
    transport: FakeWS,
    open: true,
    pings: 0,
    opens: [],
    closes: [],
    errors: [],
    connects: 0,
    isConnected() { return this.open },
    connectionState() { return this.open ? "open" : "closed" },
    ping(cb) { this.pings += 1; this.pong = cb; return true },
    onOpen(cb) { this.opens.push(cb) },
    onClose(cb) { this.closes.push(cb) },
    onError(cb) { this.errors.push(cb) },
    transportConnect() { this.connects += 1 },
  }
  return {c, doc, win, socket}
}

// The box on the page, or null; and its text.
const box = (doc) => doc.body.children.find((el) => el.id === READOUT_ID) || null
const boxLines = (doc) => (box(doc) ? box(doc).textNode.textContent : null)
const closeButton = (doc) => box(doc).children.find((el) => "data-wake-timing-close" in el.attrs)

describe("installWakeTiming", () => {
  it("is off by default: no listener, no readout, nothing stored", () => {
    const {doc, win, socket} = fakePage()
    const state = fakeState()
    const handle = installWakeTiming({socket: () => socket, win, doc, state})
    expect(handle).toBe(null)
    expect(doc.added).toEqual([])
    expect(win.added).toEqual([])
    expect(doc.body.children).toEqual([])
    expect(state.m.size).toBe(0)
    expect(socket.opens).toEqual([])
  })

  it("is switched on by ?wake_timing=on and stays on for later pages", () => {
    const state = fakeState()
    const a = fakePage("?wake_timing=on")
    expect(installWakeTiming({socket: () => a.socket, win: a.win, doc: a.doc, state})).not.toBe(null)
    expect(state.get(NAMESPACE, FLAG_KEY)).toBe(true)
    const b = fakePage("")
    expect(installWakeTiming({socket: () => b.socket, win: b.win, doc: b.doc, state})).not.toBe(null)
  })

  it("is switched off by ?wake_timing=off, which also drops the stored rows", () => {
    const state = fakeState({[`${NAMESPACE}:${FLAG_KEY}`]: true, [`${NAMESPACE}:${ROWS_KEY}`]: [{at: 1, trigger: "document"}]})
    const {doc, win, socket} = fakePage("?wake_timing=off")
    expect(installWakeTiming({socket: () => socket, win, doc, state})).toBe(null)
    expect(state.m.size).toBe(0)
    expect(doc.body.children).toEqual([])
  })

  it("reads the socket at the wake, sends one ping, and draws the box once the ping is back", () => {
    const state = fakeState({[`${NAMESPACE}:${FLAG_KEY}`]: true})
    const {c, doc, win, socket} = fakePage()
    const handle = installWakeTiming({socket: () => socket, win, doc, state, now: c.now, wall: c.wall})
    // No wake yet: nothing is drawn, the page is usable.
    expect(box(doc)).toBe(null)

    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
    c.tick(10000)
    doc.visibilityState = "visible"
    doc.fire("visibilitychange")
    doc.fire("resume")
    win.fire("online")
    expect(socket.pings).toBe(1)
    c.tick(42)
    socket.pong(42)

    const row = handle.recorder.rows().at(-1)
    expect(row).toMatchObject({trigger: "visible+resume+online", bg_ms: 10000, claimed: true, state: "open", tr: "ws", ping_ms: 42, notice_at_wake: "idle"})
    expect(aliveVerdict(row)).toBe("yes")
    expect(box(doc).id).toBe(READOUT_ID)
    expect(boxLines(doc)).toContain("open=yes alive=yes ping=42")
    expect(formatVisAt(row)).toBe("vis@resume=yes vis@online=yes")
    expect(state.get(NAMESPACE, ROWS_KEY).at(-1).ping_ms).toBe(42)
  })

  it("reads document.visibilityState when `resume` comes: no while the page is still hidden", () => {
    const state = fakeState({[`${NAMESPACE}:${FLAG_KEY}`]: true})
    const {c, doc, win, socket} = fakePage()
    const handle = installWakeTiming({socket: () => socket, win, doc, state, now: c.now, wall: c.wall})
    doc.visibilityState = "hidden"
    doc.fire("visibilitychange")
    c.tick(5000)
    doc.fire("resume")
    c.tick(9)
    doc.visibilityState = "visible"
    doc.fire("visibilitychange")
    const row = handle.recorder.rows().at(-1)
    expect(formatOrd(row)).toBe("ord=resume+0,vis+9")
    expect(formatVisAt(row)).toBe("vis@resume=no")
    socket.pong(12)
    expect(boxLines(doc)).toContain("ord=resume+0,vis+9 vis@resume=no net=no")
  })

  it("times connect attempts, the open and the rejoin of a socket that was closed at the wake", () => {
    const state = fakeState({[`${NAMESPACE}:${FLAG_KEY}`]: true})
    const {c, doc, win, socket} = fakePage()
    const handle = installWakeTiming({socket: () => socket, win, doc, state, now: c.now, wall: c.wall})
    socket.open = false
    doc.fire("resume")
    expect(socket.pings).toBe(0)
    c.tick(7)
    socket.transportConnect()
    expect(socket.connects).toBe(1)
    c.tick(50)
    socket.errors.forEach((cb) => cb())
    socket.closes.forEach((cb) => cb())
    c.tick(1000)
    socket.transportConnect()
    c.tick(400)
    socket.open = true
    socket.opens.forEach((cb) => cb())
    c.tick(10)
    win.fire("phx:page-loading-start")
    c.tick(700)
    win.fire("phx:page-loading-stop")

    const row = handle.recorder.rows().at(-1)
    expect(row).toMatchObject({claimed: false, state: "closed", closed_ms: 57, open_ms: 1457, join_start_ms: 1467, joined_ms: 2167, tr_after: "ws"})
    expect(row.tries).toEqual([
      {at_ms: 7, tr: "ws", end: "error", end_ms: 57},
      {at_ms: 1057, tr: "ws", end: "opened", end_ms: 1457},
    ])
  })

  it("dispose removes the listeners and the readout", () => {
    const state = fakeState({[`${NAMESPACE}:${FLAG_KEY}`]: true})
    const {doc, win, socket} = fakePage()
    const handle = installWakeTiming({socket: () => socket, win, doc, state})
    doc.fire("resume")
    socket.pong(5)
    expect(box(doc)).not.toBe(null)
    handle.dispose()
    expect(doc.body.children).toEqual([])
    const before = handle.recorder.rows().length
    doc.fire("resume")
    expect(handle.recorder.rows()).toHaveLength(before)
  })
})

// ── The preview-trial addition (branch exp/01a2ab9f-readout) ────────────────

describe("on by default from the server", () => {
  it("without the server's yes and without the flag, nothing is installed", () => {
    const {doc, win, socket} = fakePage()
    const state = fakeState()
    expect(serverDefault(doc)).toBe(false)
    expect(installWakeTiming({socket: () => socket, win, doc, state})).toBe(null)
    expect(doc.added).toEqual([])
    expect(win.added).toEqual([])
    expect(doc.created).toBe(0)
    expect(doc.body.children).toEqual([])
    expect(state.m.size).toBe(0)
  })

  it("the server's yes switches it on without any address or stored flag", () => {
    const {doc, win, socket} = fakePage()
    doc.serverSaysYes = true
    const state = fakeState()
    expect(serverDefault(doc)).toBe(true)
    expect(installWakeTiming({socket: () => socket, win, doc, state})).not.toBe(null)
    // On by the server's word only: the person's own flag is not written.
    expect(state.get(NAMESPACE, FLAG_KEY)).toBe(null)
  })

  it("?wake_timing=off beats the server's yes, on this page and on later ones", () => {
    const state = fakeState()
    const a = fakePage("?wake_timing=off")
    a.doc.serverSaysYes = true
    expect(installWakeTiming({socket: () => a.socket, win: a.win, doc: a.doc, state})).toBe(null)
    expect(state.get(NAMESPACE, FLAG_KEY)).toBe(false)
    const b = fakePage("")
    b.doc.serverSaysYes = true
    expect(installWakeTiming({socket: () => b.socket, win: b.win, doc: b.doc, state})).toBe(null)
    // And on again by the address.
    const d = fakePage("?wake_timing=on")
    d.doc.serverSaysYes = true
    expect(installWakeTiming({socket: () => d.socket, win: d.win, doc: d.doc, state})).not.toBe(null)
  })

  it("reads only a content of yes from that one meta tag", () => {
    const meta = (content) => ({querySelector: (sel) => (sel === `meta[name="${DEFAULT_META}"]` ? {getAttribute: () => content} : null)})
    expect(serverDefault(meta("yes"))).toBe(true)
    expect(serverDefault(meta("true"))).toBe(false)
    expect(serverDefault(meta(""))).toBe(false)
    expect(serverDefault({querySelector: () => null})).toBe(false)
    expect(serverDefault({})).toBe(false)
    expect(wakeTimingEnabled(fakeState(), false)).toBe(false)
    expect(wakeTimingEnabled(fakeState(), true)).toBe(true)
  })
})

describe("the box: eight wakes, numbered", () => {
  const at = new Date(2026, 0, 2, 3, 4, 5).getTime()
  const wakeRow = (i) => ({
    at: at + i * 60000,
    trigger: "visible",
    bg_ms: i * 1000,
    claimed: true,
    state: "open",
    tr: "ws",
    tr_after: null,
    ping_ms: 10 + i,
    closed_ms: null,
    tries: [],
    open_ms: null,
    join_start_ms: null,
    joined_ms: null,
    notice_at_wake: "idle",
    notice: [],
    msg_ms: null,
    reloaded: false,
    ord: [{ev: "visible", at_ms: 0}],
    net: false,
    ping_before_open: true,
  })

  it("shows the newest eight wakes, numbered by their place, and no page loads", () => {
    const rows = []
    for (let i = 1; i <= 11; i++) {
      rows.push(wakeRow(i))
      rows.push({at: at + i * 60000 + 1, trigger: "document", nav: "navigate", after_wake_ms: null})
    }
    const text = boxText(rows)
    expect(BOX_WAKES).toBe(8)
    expect(text).not.toContain("page load")
    const numbered = text.split("\n").filter((l) => /^\d+\. /.test(l))
    expect(numbered.map((l) => l.split(".")[0])).toEqual(["4", "5", "6", "7", "8", "9", "10", "11"])
    expect(numbered[7]).toContain("ping=21")
    expect(text.split("\n")[0]).toBe("Wake timing: last 8 wakes, newest last. Times in ms after the wake.")
  })

  it("keeps the fields as they are in each wake", () => {
    const text = boxText([wakeRow(1)])
    expect(text).toContain(`1. ${formatRow(wakeRow(1))}`)
    expect(text).toContain("tr=ws")
    expect(text).toContain("tries=0")
    expect(text).toContain("notice=none")
    expect(text).toContain("ping=11")
  })

  it("says so when there is no wake yet", () => {
    expect(boxText([{at, trigger: "document", nav: "navigate", after_wake_ms: null}])).toBe(
      "Wake timing: last 0 wakes, newest last. Times in ms after the wake.\nNo wake yet.",
    )
  })
})

describe("readyToShow: the box waits until the page is back and the notice is gone", () => {
  const alive = {claimed: true, ping_ms: null, closed_ms: null, open_ms: null, joined_ms: null, tries: []}
  const lost = {claimed: false, ping_ms: null, closed_ms: 3, open_ms: null, joined_ms: null, tries: [{at_ms: 1}]}
  const ok = {connected: true, notice: "idle"}

  it("a socket that stayed: after its ping, or after the settle time", () => {
    expect(readyToShow(alive, {...ok, elapsedMs: 100})).toBe(false)
    expect(readyToShow({...alive, ping_ms: 40}, {...ok, elapsedMs: 100})).toBe(true)
    expect(readyToShow(alive, {...ok, elapsedMs: SETTLE_MS})).toBe(true)
  })

  it("a socket that was lost: only after the new socket is open AND the page has rejoined", () => {
    expect(readyToShow(lost, {...ok, elapsedMs: 60000})).toBe(false)
    expect(readyToShow({...lost, open_ms: 250}, {...ok, elapsedMs: 60000})).toBe(false)
    expect(readyToShow({...lost, open_ms: 250, joined_ms: 1000}, {...ok, elapsedMs: 1100})).toBe(true)
    // Claimed open, then closed after the wake: the same rule.
    expect(readyToShow({...alive, ping_ms: 30, closed_ms: 12}, {...ok, elapsedMs: 5000})).toBe(false)
  })

  it("never while the notice is on screen or waiting, and never while the socket is down", () => {
    const back = {...lost, open_ms: 250, joined_ms: 1000}
    for (const notice of ["pending", "reconnecting", "up_to_date", "escalated"]) {
      expect(readyToShow(back, {connected: true, notice, elapsedMs: 5000})).toBe(false)
    }
    expect(readyToShow(back, {connected: false, notice: "idle", elapsedMs: 5000})).toBe(false)
    expect(readyToShow(null, ok)).toBe(false)
  })
})

describe("the box on the page", () => {
  function started() {
    const state = fakeState({[`${NAMESPACE}:${FLAG_KEY}`]: true})
    const page = fakePage()
    const handle = installWakeTiming({socket: () => page.socket, win: page.win, doc: page.doc, state, now: page.c.now, wall: page.c.wall})
    return {...page, handle, state}
  }

  it("is not drawn while a lost socket is coming back, nor while the notice is up", () => {
    const {c, doc, win, socket, handle} = started()
    socket.open = false
    doc.fire("resume")
    expect(box(doc)).toBe(null)
    c.tick(10)
    socket.transportConnect()
    doc.notice = "reconnecting"
    handle.check()
    c.tick(400)
    socket.open = true
    socket.opens.forEach((cb) => cb())
    expect(box(doc)).toBe(null)
    c.tick(600)
    doc.notice = "up_to_date"
    win.fire("phx:page-loading-stop")
    // The page is back, the "Up to date" pill is still on screen.
    expect(box(doc)).toBe(null)
    c.tick(1500)
    doc.notice = "idle"
    handle.check()
    expect(box(doc)).not.toBe(null)
    expect(boxLines(doc)).toContain("sock=410")
    expect(boxLines(doc)).toContain("join=-..1010")
  })

  it("goes away at the next wake and comes back when that wake has settled", () => {
    const {c, doc, socket} = started()
    doc.fire("resume")
    socket.pong(20)
    expect(box(doc)).not.toBe(null)
    c.tick(5000)
    doc.fire("resume")
    expect(box(doc)).toBe(null)
    socket.pong(30)
    expect(box(doc)).not.toBe(null)
    expect(boxLines(doc)).toContain("2. ")
  })

  it("the x closes it until the next wake", () => {
    const {c, doc, socket, handle} = started()
    doc.fire("resume")
    socket.pong(20)
    expect(closeButton(doc).attrs["aria-label"]).toBe("Close wake timing")
    closeButton(doc).click()
    expect(box(doc)).toBe(null)
    // A late field of the same wake does not bring it back.
    handle.recorder.messageArrived()
    handle.check()
    expect(box(doc)).toBe(null)
    c.tick(5000)
    doc.fire("resume")
    socket.pong(20)
    expect(box(doc)).not.toBe(null)
  })

  it("covers the page below the status bar and writes nothing but the wake lines", () => {
    const {doc, socket} = started()
    doc.fire("resume")
    socket.pong(20)
    const css = box(doc).style.cssText
    expect(css).toContain("position:fixed")
    expect(css).toContain("top:env(safe-area-inset-top, 0px)")
    expect(css).toContain("left:0;right:0;bottom:0")
    expect(css).toContain("background:#000")
    expect(boxLines(doc).split("\n")[0]).toBe("Wake timing: last 1 wake, newest last. Times in ms after the wake.")
  })
})
