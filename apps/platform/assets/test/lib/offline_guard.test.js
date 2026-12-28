import {describe, it, expect, beforeEach, afterEach, vi} from "vitest"
import {
  installOfflineGuard,
  guardOffline,
  clickPushes,
  showOfflineToast,
  OFFLINE_TEXT,
  OFFLINE_TOAST_ID,
} from "../../js/lib/offline_guard.js"
import {createReconnectEscalation, QUIET_RECONNECT_MS} from "../../js/lib/reconnect_escalation.js"
import {TOAST_VARIANTS} from "../../js/lib/status_toast.js"

/**
 * Hold back changes while offline (task 01a296f2 stage 3,
 * ./js/lib/offline_guard.js). Plain node (no jsdom): a small fake page with
 * a window that dispatches like the browser (window capture listeners, then
 * the target's own listeners, then window bubble listeners, then the default
 * action), and a LiveSocket stand-in whose bubble-phase handlers record what
 * LiveView would have pushed.
 */

class El {
  constructor(doc, tag, attrs = {}) {
    this.doc = doc
    this.ownerDocument = doc
    this.tagName = tag.toUpperCase()
    this.attrs = new Map(Object.entries(attrs))
    this.children = []
    this.parent = null
    this.listeners = {}
    this.classes = new Set()
    this.style = {}
    this.dataset = {}
    this.hidden = false
    this.value = ""
    this.textContent = ""
    const self = this
    this.classList = {
      add: (c) => self.classes.add(c),
      remove: (c) => self.classes.delete(c),
      contains: (c) => self.classes.has(c),
    }
  }
  set className(v) {
    this.classes = new Set(v.split(/\s+/).filter(Boolean))
  }
  get className() {
    return [...this.classes].join(" ")
  }
  set id(v) {
    this.attrs.set("id", v)
  }
  get id() {
    return this.attrs.get("id")
  }
  getAttribute(n) {
    return this.attrs.has(n) ? this.attrs.get(n) : null
  }
  setAttribute(n, v) {
    this.attrs.set(n, String(v))
  }
  hasAttribute(n) {
    return this.attrs.has(n)
  }
  appendChild(c) {
    c.parent = this
    this.children.push(c)
    return c
  }
  addEventListener(t, fn) {
    ;(this.listeners[t] ||= []).push(fn)
  }
  // Supports the selectors the module uses: [attr], [attr].class, #id.
  matches(sel) {
    return sel.split(",").some((one) => {
      const s = one.trim()
      if (s.startsWith("#")) return this.id === s.slice(1)
      const m = s.match(/^\[([\w-]+)\](?:\.([\w-]+))?$/)
      if (!m) throw new Error(`fake DOM cannot parse ${s}`)
      return this.attrs.has(m[1]) && (!m[2] || this.classes.has(m[2]))
    })
  }
  closest(sel) {
    let n = this
    while (n && n !== this.doc.body) {
      if (n.matches(sel)) return n
      n = n.parent
    }
    return null
  }
  querySelector(sel) {
    for (const c of this.children) {
      if (c.matches(sel)) return c
      const deep = c.querySelector(sel)
      if (deep) return deep
    }
    return null
  }
  getBoundingClientRect() {
    return {top: 700, left: 400, width: 800}
  }
}

function fakeDoc() {
  const doc = {}
  doc.body = new El(doc, "body")
  doc.createElement = (tag) => new El(doc, tag)
  doc.querySelector = (s) => doc.body.querySelector(s)
  doc.getElementById = (id) => doc.body.querySelector(`#${id}`)
  return doc
}

function fakeWin() {
  const capture = {}
  const bubble = {}
  const win = {
    innerHeight: 844,
    addEventListener(t, fn, opt) {
      ;((opt === true ? capture : bubble)[t] ||= []).push(fn)
    },
    removeEventListener(t, fn, opt) {
      const set = opt === true ? capture : bubble
      set[t] = (set[t] || []).filter((f) => f !== fn)
    },
    dispatch(type, target) {
      let stopped = false
      let immediate = false
      const e = {
        type,
        target,
        defaultPrevented: false,
        preventDefault() {
          this.defaultPrevented = true
        },
        stopPropagation() {
          stopped = true
        },
        stopImmediatePropagation() {
          stopped = true
          immediate = true
        },
      }
      for (const fn of capture[type] || []) {
        fn(e)
        if (immediate) break
      }
      // Target and ancestors (bubble), then window bubble.
      for (let n = target; n && !stopped; n = n.parent) for (const fn of n.listeners[type] || []) fn(e)
      if (!stopped) for (const fn of bubble[type] || []) fn(e)
      return e
    },
  }
  return win
}

// LiveView stand-in: its window bubble handlers push what LiveView would.
function fakeLiveView(win) {
  const lv = {connected: true, pushes: []}
  win.addEventListener("submit", (e) => {
    if (!e.target.hasAttribute("phx-submit")) return
    e.preventDefault()
    if (lv.connected) lv.pushes.push(["submit", e.target.getAttribute("phx-submit")])
  })
  win.addEventListener("click", (e) => {
    const el = e.target.closest("[phx-click]")
    if (!el) return
    el.classList.add("phx-click-loading")
    if (lv.connected) lv.pushes.push(["click", el.getAttribute("phx-click")])
  })
  return lv
}

const JS_TOGGLE = JSON.stringify([["toggle", {to: "#menu"}]])
const JS_SHOW_HIDE = JSON.stringify([["show", {to: "#a"}], ["hide", {to: "#b"}], ["add_class", {names: ["x"]}]])
const JS_TOGGLE_PUSH = JSON.stringify([["toggle", {to: "#menu"}], ["push", {event: "approve"}]])

function setup() {
  const doc = fakeDoc()
  const win = fakeWin()
  const main = doc.body.appendChild(new El(doc, "div", {"data-phx-main": ""}))
  main.classList.add("phx-connected")
  const ls = {up: true, isConnected: () => ls.up}
  const toasts = []
  const guard = installOfflineGuard({liveSocket: () => ls, win, doc, showToast: () => toasts.push(OFFLINE_TEXT)})
  const lv = fakeLiveView(win)

  // The thread reply composer, reduced to what compose_input.js does in the
  // form's OWN submit listener (data-clear-on-submit): clear the field and
  // drop the localStorage draft.
  const storage = new Map([["draft:thread:t1", "half a thought"]])
  const form = main.appendChild(new El(doc, "form", {id: "compose-form", "phx-submit": "send_message"}))
  const field = form.appendChild(new El(doc, "textarea", {"data-clear-on-submit": ""}))
  field.value = "half a thought"
  form.addEventListener("submit", () => {
    field.value = ""
    storage.delete("draft:thread:t1")
  })

  const approve = main.appendChild(new El(doc, "button", {"phx-click": "plan_approve"}))
  const approveIcon = approve.appendChild(new El(doc, "span", {}))
  const toggle = main.appendChild(new El(doc, "button", {"phx-click": JS_TOGGLE}))
  const showHide = main.appendChild(new El(doc, "button", {"phx-click": JS_SHOW_HIDE}))
  const togglePush = main.appendChild(new El(doc, "button", {"phx-click": JS_TOGGLE_PUSH}))
  const filter = main.appendChild(new El(doc, "form", {"phx-change": "filter"}))

  const down = () => {
    ls.up = false
    lv.connected = false
    main.classList.remove("phx-connected")
  }
  return {doc, win, main, ls, lv, guard, toasts, storage, form, field, approve, approveIcon, toggle, showHide, togglePush, filter, down}
}

describe("offline_guard", () => {
  let t
  beforeEach(() => {
    t = setup()
  })
  afterEach(() => t.guard.dispose())

  it("a submit while disconnected is prevented and shows the toast", () => {
    t.down()
    const e = t.win.dispatch("submit", t.form)
    expect(e.defaultPrevented).toBe(true)
    expect(t.toasts).toEqual([OFFLINE_TEXT])
    expect(t.lv.pushes).toEqual([])
  })

  it("a blocked send leaves the composer value and its draft key in place", () => {
    t.down()
    t.win.dispatch("submit", t.form)
    expect(t.field.value).toBe("half a thought")
    expect(t.storage.get("draft:thread:t1")).toBe("half a thought")
  })

  it("a push click while disconnected is prevented, shows the toast, and leaves no loading class", () => {
    t.down()
    const e = t.win.dispatch("click", t.approve)
    expect(e.defaultPrevented).toBe(true)
    expect(t.toasts).toEqual([OFFLINE_TEXT])
    expect(t.approve.classList.contains("phx-click-loading")).toBe(false)
  })

  it("a click on a child inside a phx-click button is blocked", () => {
    t.down()
    const e = t.win.dispatch("click", t.approveIcon)
    expect(e.defaultPrevented).toBe(true)
    expect(t.toasts).toHaveLength(1)
    expect(t.lv.pushes).toEqual([])
    expect(t.approve.classList.contains("phx-click-loading")).toBe(false)
  })

  it("a mixed JS command list with a push op (toggle + push) is blocked", () => {
    t.down()
    const e = t.win.dispatch("click", t.togglePush)
    expect(e.defaultPrevented).toBe(true)
    expect(t.toasts).toHaveLength(1)
  })

  it("JS-only clicks while disconnected are NOT prevented", () => {
    t.down()
    for (const el of [t.toggle, t.showHide]) {
      const e = t.win.dispatch("click", el)
      expect(e.defaultPrevented).toBe(false)
      // LiveView still gets it and runs the client commands.
      expect(el.classList.contains("phx-click-loading")).toBe(true)
    }
    expect(t.toasts).toEqual([])
  })

  it("a modal close marked data-offline-ok (JS.hide + push) runs while disconnected, with no toast", () => {
    // AssigneesComponent's Cancel: hide the modal on the client; the push
    // only clears @show_assignee_modal, and a dropped one is harmless.
    const cancel = t.main.appendChild(
      new El(t.doc, "button", {
        "phx-click": JSON.stringify([["hide", {to: "#assignee-modal"}], ["push", {event: "close_assignee_modal"}]]),
        "data-offline-ok": "",
      }),
    )
    const label = cancel.appendChild(new El(t.doc, "span", {}))
    t.down()
    const e = t.win.dispatch("click", label)
    expect(e.defaultPrevented).toBe(false)
    expect(t.toasts).toEqual([])
    // LiveView received it and ran the command list (the hide).
    expect(cancel.classList.contains("phx-click-loading")).toBe(true)
  })

  it("phx-change typing while disconnected is not blocked", () => {
    t.down()
    const e = t.win.dispatch("change", t.filter)
    expect(e.defaultPrevented).toBe(false)
    const s = t.win.dispatch("submit", t.filter)
    expect(t.toasts).toEqual([])
    expect(s.defaultPrevented).toBe(false)
  })

  it("a connected submit passes, and the composer then clears as it always did", () => {
    const e = t.win.dispatch("submit", t.form)
    expect(t.toasts).toEqual([])
    expect(t.lv.pushes).toEqual([["submit", "send_message"]])
    expect(e.defaultPrevented).toBe(true) // LiveView's own, not the guard's
    expect(t.field.value).toBe("")
  })

  it("a connected push click passes", () => {
    t.win.dispatch("click", t.approveIcon)
    expect(t.lv.pushes).toEqual([["click", "plan_approve"]])
    expect(t.toasts).toEqual([])
  })

  it("holds while the socket is up but the main view has not rejoined", () => {
    t.main.classList.remove("phx-connected")
    t.win.dispatch("submit", t.form)
    expect(t.toasts).toHaveLength(1)
  })

  it("does nothing on a page with no main LiveView", () => {
    t.main.attrs.delete("data-phx-main")
    t.ls.up = false
    const e = t.win.dispatch("click", t.approve)
    expect(e.defaultPrevented).toBe(false)
  })

  it("guardOffline() is false while connected and true (with the toast) while disconnected", () => {
    expect(guardOffline()).toBe(false)
    t.down()
    expect(guardOffline()).toBe(true)
    expect(t.toasts).toEqual([OFFLINE_TEXT])
  })
})

// Task 01a2ab9f stage 3. For up to QUIET_RECONNECT_MS a lost connection
// shows no notice. A Send pressed in that time must not be lost and must not
// arrive twice: the guard decides from the socket and the main view, never
// from the notice, so it holds the send, keeps the text and says so at once.
describe("Send during the quiet window", () => {
  let t, engine, states, now, timers
  beforeEach(() => {
    t = setup()
    states = []
    now = 0
    timers = []
    engine = createReconnectEscalation({
      now: () => now,
      setTimeout: (fn, ms) => {
        const timer = {fn, at: now + ms, cleared: false}
        timers.push(timer)
        return timer
      },
      clearTimeout: (timer) => {
        if (timer) timer.cleared = true
      },
      onState: (s) => states.push(s.state),
    })
  })
  afterEach(() => t.guard.dispose())

  const up = () => {
    t.ls.up = true
    t.lv.connected = true
    t.main.classList.add("phx-connected")
  }

  it("socket down, notice still quiet: the send is held, the text is kept, the toast shows at once", () => {
    t.down()
    engine.socketLost("client")
    now = QUIET_RECONNECT_MS - 1
    expect(states).toEqual(["pending"]) // nothing on screen yet
    const e = t.win.dispatch("submit", t.form)
    expect(e.defaultPrevented).toBe(true)
    expect(t.lv.pushes).toEqual([]) // nothing was sent
    expect(t.field.value).toBe("half a thought") // nothing was cleared
    expect(t.storage.get("draft:thread:t1")).toBe("half a thought")
    expect(t.toasts).toEqual([OFFLINE_TEXT])
  })

  it("socket up again but the page not yet rejoined: still held", () => {
    t.down()
    engine.socketLost("client")
    t.ls.up = true // the new socket is open, the view has not joined
    t.win.dispatch("submit", t.form)
    expect(t.lv.pushes).toEqual([])
    expect(t.field.value).toBe("half a thought")
    expect(t.toasts).toEqual([OFFLINE_TEXT])
  })

  it("pressed again after the quiet rejoin, the same text goes out exactly once", () => {
    t.down()
    engine.socketLost("client")
    t.win.dispatch("submit", t.form) // held
    t.win.dispatch("submit", t.form) // an impatient second press: held too
    up()
    engine.recovered({changed: false})
    expect(states).toEqual(["pending", "idle"]) // the whole loss was silent
    expect(t.lv.pushes).toEqual([]) // a held send is never replayed by itself
    t.win.dispatch("submit", t.form)
    expect(t.lv.pushes).toEqual([["submit", "send_message"]])
    expect(t.field.value).toBe("")
    expect(t.toasts).toHaveLength(2)
  })
})

describe("clickPushes", () => {
  it("reads plain event names and push ops, and resolves exec", () => {
    expect(clickPushes("approve")).toBe(true)
    expect(clickPushes(JS_TOGGLE)).toBe(false)
    expect(clickPushes(JS_TOGGLE_PUSH)).toBe(true)
    expect(clickPushes(JSON.stringify([["navigate", {href: "/x"}]]))).toBe(false)
    const doc = fakeDoc()
    const el = doc.body.appendChild(new El(doc, "button", {"data-confirm": JSON.stringify([["push", {event: "go"}]])}))
    expect(clickPushes(JSON.stringify([["exec", {attr: "data-confirm"}]]), el)).toBe(true)
  })
})

describe("the offline toast", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  it("is one quiet status toast that closes itself after about 3 s", () => {
    const doc = fakeDoc()
    const win = fakeWin()
    doc.body.appendChild(new El(doc, "form", {id: "compose-form"}))
    const a = showOfflineToast(doc, win)
    const b = showOfflineToast(doc, win)
    expect(a).toBe(b)
    expect(doc.body.children.filter((c) => c.id === OFFLINE_TOAST_ID)).toHaveLength(1)
    expect(a.getAttribute("role")).toBe("status")
    expect(a.getAttribute("aria-live")).toBe("polite")
    expect(a.children.map((c) => c.textContent)).toContain(OFFLINE_TEXT)
    // Surface tokens, a border, a muted icon; no error colour, no primary fill.
    expect(a.className).toBe(TOAST_VARIANTS.surface)
    for (const cls of ["bg-base-200", "text-base-content", "border", "border-edge"]) expect(a.classList.contains(cls)).toBe(true)
    expect(a.className).not.toMatch(/error|primary|bg-base-content/)
    expect(a.children[0].className).toMatch(/text-subtle/)
    expect(a.children[0].getAttribute("aria-hidden")).toBe("true")
    // Above the composer (its top is at 700 in the fake), not over it.
    expect(a.style.bottom).toBe(`${844 - 700 + 8}px`)
    // Centred over the composer (the right-hand pane on desktop), not the window.
    expect(a.style.left).toBe("800px")
    expect(a.style.transform).toBe("translateX(-50%)")
    expect(OFFLINE_TEXT).not.toMatch(/credit|cost|price|\$/i)

    vi.advanceTimersByTime(2999)
    expect(a.hidden).toBe(false)
    vi.advanceTimersByTime(1)
    expect(a.hidden).toBe(true)
  })
})
