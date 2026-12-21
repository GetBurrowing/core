import {describe, it, expect, beforeEach} from "vitest"
import {installCatchUp} from "../../js/lib/catch_up.js"

/**
 * Catch up after a reconnect without moving the reader (task 01a296f2 stage
 * 4, ./js/lib/catch_up.js). A fake scroller lays rows out from their heights
 * and scrollTop, so getBoundingClientRect follows scrolling the way the
 * browser's does. `rejoinJump()` reproduces what was measured on the dev rig:
 * the rejoin patch moves the timeline to the bottom.
 */

const SC_TOP = 100

function fakePage(rowCount = 60, rowHeight = 40, clientHeight = 400) {
  const rows = []
  const sc = {
    scrollTop: 0,
    clientHeight,
    get scrollHeight() {
      return rows.length * rowHeight
    },
    getBoundingClientRect: () => ({top: SC_TOP}),
    querySelectorAll: () => rows,
  }
  const makeRow = (i) => ({
    attrs: {"data-message-id": `m${i}`},
    getAttribute(n) {
      return this.attrs[n] ?? null
    },
    getBoundingClientRect() {
      const idx = rows.indexOf(this)
      const top = SC_TOP + idx * rowHeight - sc.scrollTop
      return {top, bottom: top + rowHeight}
    },
  })
  for (let i = 0; i < rowCount; i++) rows.push(makeRow(i))

  const doc = {
    body: {id: ""},
    activeElement: null,
    els: {},
    threads: [],
    querySelector(sel) {
      if (sel === "#chat-message-scroller") return sc
      const m = sel.match(/^\[data-message-id="(.+)"\]$/)
      if (m) return this.els[`row-${m[1]}`] || null
      return null
    },
    querySelectorAll(sel) {
      if (sel !== '.thread-replies[id^="inline-thread-"]') throw new Error(`fake doc cannot query ${sel}`)
      return this.threads
    },
    getElementById(id) {
      return this.els[id] || null
    },
  }
  doc.activeElement = doc.body
  const field = {
    id: "compose_text",
    value: "draft in progress",
    selectionStart: 5,
    selectionEnd: 5,
    focusCalls: [],
    blurCalls: 0,
    focus(opts) {
      this.focusCalls.push(opts)
      doc.activeElement = this
    },
    blur() {
      this.blurCalls += 1
      doc.activeElement = doc.body
    },
    setSelectionRange(a, b) {
      this.selectionStart = a
      this.selectionEnd = b
    },
  }
  doc.els.compose_text = field

  const timers = []
  const win = {
    addEventListener: (t, fn) => (win.listeners[t] = fn),
    removeEventListener: () => {},
    listeners: {},
  }
  const setTimer = (fn, ms) => {
    const t = {fn, ms, cleared: false}
    timers.push(t)
    return t
  }
  const runTimers = () => {
    for (const t of timers.splice(0).sort((a, b) => a.ms - b.ms)) if (!t.cleared) t.fn()
  }
  const firstVisible = () => rows.find((r) => r.getBoundingClientRect().bottom > SC_TOP + 1)
  // An open inline thread on message `id`: its region, its replies container
  // and its reply box (a ComposeInput field).
  const openThread = (id) => {
    const region = {id: `inline-thread-region-${id}`}
    const replies = {id: `inline-thread-${id}`}
    const box = {
      id: `inline-thread-compose-${id}`,
      selectionStart: 0,
      selectionEnd: 0,
      focusCalls: [],
      focus(opts) {
        this.focusCalls.push(opts)
        doc.activeElement = this
      },
      setSelectionRange(a, b) {
        this.selectionStart = a
        this.selectionEnd = b
      },
    }
    doc.els[region.id] = region
    doc.els[replies.id] = replies
    doc.els[box.id] = box
    doc.threads.push(replies)
    return {region, replies, box}
  }
  // What the rejoin's remount did: the thread is collapsed, its box gone.
  const collapse = (id) => {
    delete doc.els[`inline-thread-${id}`]
    delete doc.els[`inline-thread-compose-${id}`]
    doc.threads = doc.threads.filter((t) => t.id !== `inline-thread-${id}`)
    if (doc.activeElement && doc.activeElement.id === `inline-thread-compose-${id}`) doc.activeElement = doc.body
  }
  return {sc, rows, doc, field, win, setTimer, runTimers, firstVisible, makeRow, rowHeight, openThread, collapse}
}

describe("catch_up", () => {
  let p, api, reopened
  beforeEach(() => {
    p = fakePage()
    reopened = []
    api = installCatchUp({
      doc: p.doc,
      win: p.win,
      setTimer: p.setTimer,
      clearTimer: (t) => (t.cleared = true),
      reopenThread: (id, el) => reopened.push([id, el.id]),
    })
  })

  const rejoinJump = () => {
    p.sc.scrollTop = p.sc.scrollHeight - p.sc.clientHeight
  }

  it("restores the first visible message at the same offset after the rejoin moved the timeline", () => {
    p.sc.scrollTop = 1010 // m25 visible, 10 px cut off at the top
    const anchor = p.firstVisible()
    const before = anchor.getBoundingClientRect().top - SC_TOP
    api.snapshot()
    rejoinJump()
    expect(p.firstVisible()).not.toBe(anchor)
    api.restore()
    p.runTimers()
    expect(p.firstVisible()).toBe(anchor)
    expect(anchor.getBoundingClientRect().top - SC_TOP).toBe(before)
  })

  it("keeps the anchor when messages that arrived during the drop are appended below it", () => {
    p.sc.scrollTop = 800
    const anchor = p.firstVisible()
    api.snapshot()
    p.rows.push(p.makeRow(60), p.makeRow(61))
    rejoinJump()
    api.restore()
    p.runTimers()
    expect(p.firstVisible()).toBe(anchor)
    expect(anchor.getBoundingClientRect().top).toBe(SC_TOP)
  })

  it("keeps a reader who was pinned to the bottom at the bottom, with the new messages in view", () => {
    p.sc.scrollTop = p.sc.scrollHeight - p.sc.clientHeight
    api.snapshot()
    p.rows.push(p.makeRow(60), p.makeRow(61))
    api.restore()
    p.runTimers()
    expect(p.sc.scrollHeight - p.sc.scrollTop - p.sc.clientHeight).toBeLessThanOrEqual(0)
  })

  it("re-applies while the layout settles, but stops once the reader scrolls by hand", () => {
    p.sc.scrollTop = 800
    const anchor = p.firstVisible()
    api.snapshot()
    rejoinJump()
    api.restore()
    p.win.listeners.wheel()
    p.sc.scrollTop = 200 // the reader moved on purpose
    p.runTimers()
    expect(p.sc.scrollTop).toBe(200)
    expect(p.firstVisible()).not.toBe(anchor)
  })

  it("a still-focused composer is never blurred or refocused, and its caret is left alone", () => {
    p.field.focus()
    p.field.focusCalls = []
    api.snapshot()
    p.field.selectionStart = p.field.selectionEnd = 9 // typed during the drop
    api.restore()
    p.runTimers()
    expect(p.field.focusCalls).toEqual([])
    expect(p.field.blurCalls).toBe(0)
    expect(p.field.selectionStart).toBe(9)
  })

  it("refocuses without scrolling and restores the caret when the rejoin lost focus", () => {
    p.field.focus()
    p.field.setSelectionRange(3, 8)
    p.field.focusCalls = []
    api.snapshot()
    p.doc.activeElement = p.doc.body // the rejoin patch dropped focus
    p.field.setSelectionRange(0, 0)
    api.restore()
    expect(p.field.focusCalls).toEqual([{preventScroll: true}])
    expect([p.field.selectionStart, p.field.selectionEnd]).toEqual([3, 8])
  })

  it("does not steal focus back from something the person focused while offline", () => {
    p.field.focus()
    api.snapshot()
    const other = {id: "search"}
    p.doc.activeElement = other
    p.field.focusCalls = []
    api.restore()
    expect(p.field.focusCalls).toEqual([])
    expect(p.doc.activeElement).toBe(other)
  })

  it("restore without a snapshot does nothing, and a snapshot is used once", () => {
    api.restore()
    p.runTimers()
    expect(p.sc.scrollTop).toBe(0)
    p.sc.scrollTop = 800
    api.snapshot()
    api.restore()
    p.runTimers()
    p.sc.scrollTop = 0
    api.restore()
    p.runTimers()
    expect(p.sc.scrollTop).toBe(0)
  })

  it("reopens a thread the rejoin collapsed, once, and leaves a still-open one alone", () => {
    p.openThread("a")
    p.openThread("b")
    api.snapshot()
    p.collapse("a")
    api.restore()
    p.runTimers()
    expect(reopened).toEqual([["a", "inline-thread-region-a"]])
  })

  it("does not reopen a thread whose message left the window", () => {
    p.openThread("gone")
    api.snapshot()
    p.collapse("gone")
    delete p.doc.els["inline-thread-region-gone"]
    api.restore()
    expect(reopened).toEqual([])
  })

  it("reopens a thread with no replies yet through its message row", () => {
    p.openThread("first")
    api.snapshot()
    p.collapse("first")
    delete p.doc.els["inline-thread-region-first"] // no replies: no region when collapsed
    p.doc.els["row-first"] = {id: "message-row-first"}
    api.restore()
    expect(reopened).toEqual([["first", "message-row-first"]])
  })

  it("puts focus and caret back in a reply box once its reopened thread is there again", () => {
    const t = p.openThread("a")
    t.box.focus()
    t.box.setSelectionRange(4, 4) // "held reply", caret after "held"
    t.box.focusCalls = []
    api.snapshot()
    p.collapse("a")
    api.restore()
    expect(reopened).toEqual([["a", "inline-thread-region-a"]])
    // The server's reply re-renders the thread: a new box mounts.
    const again = p.openThread("a")
    p.runTimers()
    expect(again.box.focusCalls).toEqual([{preventScroll: true}])
    expect([again.box.selectionStart, again.box.selectionEnd]).toEqual([4, 4])
  })
})
