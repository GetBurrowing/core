import {describe, it, expect, beforeEach, vi} from "vitest"
import {installOfflineNav} from "../../js/lib/offline_nav.js"
import {installNavPending} from "../../js/lib/nav_pending.js"
import {installInAppLinks} from "../../js/lib/in_app_links.js"

/**
 * Held navigation taps while the socket is down (task 01a296f2 stage 1,
 * ./js/lib/offline_nav.js). vitest runs in plain node (no jsdom), so the page
 * is a small fake: anchors with attributes, `closest`/`matches` over the
 * selector lists the modules use, a window with capture/bubble click
 * listeners, and a LiveSocket stub that records navigations. A "location
 * change" is anything that would leave the page: LiveView following the href
 * itself while disconnected (Browser.redirect) or a historyRedirect /
 * pushHistoryPatch issued while still disconnected.
 */

function parseCompound(sel) {
  const out = {tag: null, classes: [], attrs: []}
  const re = /^[a-z]+|\.[\w-]+|\[([\w-]+)(?:="([^"]*)")?\]/g
  let m
  let consumed = 0
  const s = sel.trim()
  while ((m = re.exec(s))) {
    if (m.index !== consumed) throw new Error(`fake DOM cannot parse ${sel}`)
    consumed = re.lastIndex
    if (m[0][0] === ".") out.classes.push(m[0].slice(1))
    else if (m[0][0] === "[") out.attrs.push([m[1], m[2]])
    else out.tag = m[0]
  }
  if (consumed !== s.length) throw new Error(`fake DOM cannot parse ${sel}`)
  return out
}

class El {
  constructor(doc, tag, {cls = [], attrs = {}} = {}) {
    this.doc = doc
    this.tagName = tag
    this.attrs = new Map(Object.entries(attrs))
    this.classes = new Set(cls)
    this.children = []
    this.parent = null
    const self = this
    this.classList = {
      add: (c) => self.classes.add(c),
      remove: (c) => self.classes.delete(c),
      contains: (c) => self.classes.has(c),
    }
  }
  getAttribute(n) {
    return this.attrs.has(n) ? this.attrs.get(n) : null
  }
  setAttribute(n, v) {
    this.attrs.set(n, String(v))
  }
  removeAttribute(n) {
    this.attrs.delete(n)
  }
  hasAttribute(n) {
    return this.attrs.has(n)
  }
  appendChild(c) {
    c.parent = this
    this.children.push(c)
    return c
  }
  get isConnected() {
    let n = this
    while (n.parent) n = n.parent
    return n === this.doc.body
  }
  matchesOne(sel) {
    const c = parseCompound(sel)
    if (c.tag && c.tag !== this.tagName) return false
    if (!c.classes.every((k) => this.classes.has(k))) return false
    return c.attrs.every(([n, v]) => this.attrs.has(n) && (v === undefined || this.attrs.get(n) === v))
  }
  matches(list) {
    return list.split(",").some((s) => this.matchesOne(s))
  }
  closest(list) {
    let n = this
    while (n && n !== this.doc.body) {
      if (n.matches(list)) return n
      n = n.parent
    }
    return null
  }
  querySelectorAll(list) {
    const out = []
    const walk = (n) => {
      for (const c of n.children) {
        if (c.matches(list)) out.push(c)
        walk(c)
      }
    }
    walk(this)
    return out
  }
  querySelector(list) {
    return this.querySelectorAll(list)[0] || null
  }
}

function fakeDoc() {
  const doc = {listeners: []}
  doc.body = new El(doc, "body")
  doc.querySelector = (s) => doc.body.querySelector(s)
  doc.querySelectorAll = (s) => doc.body.querySelectorAll(s)
  doc.getElementById = () => null
  doc.addEventListener = (t, fn) => doc.listeners.push([t, fn])
  doc.removeEventListener = () => {}
  return doc
}

function fakeWin(doc) {
  const capture = []
  const bubble = []
  const other = {}
  const win = {
    location: {href: "https://app.test/chat", origin: "https://app.test", pathname: "/chat", assign: vi.fn()},
    addEventListener(t, fn, opt) {
      if (t === "click") (opt === true ? capture : bubble).push(fn)
      else (other[t] ||= []).push(fn)
    },
    removeEventListener() {},
    // Dispatch a click the way the browser would: window capture listeners in
    // order (stopImmediatePropagation ends the walk), then document bubble
    // listeners and window bubble listeners unless propagation was stopped,
    // then the default action (follow the href) unless prevented.
    click(target, extra = {}) {
      let stopped = false
      let immediate = false
      const e = {
        target,
        type: "click",
        isTrusted: true,
        button: 0,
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
        ...extra,
      }
      for (const fn of capture) {
        fn(e)
        if (immediate) break
      }
      if (!stopped) for (const [t, fn] of doc.listeners) if (t === "click" && !stopped) fn(e)
      if (!stopped) for (const fn of bubble) if (!stopped) fn(e)
      if (!e.defaultPrevented) {
        const a = target.closest("a[href]")
        if (a) win.followed.push(a.getAttribute("href"))
      }
      return e
    },
    fire(t, detail = {}) {
      for (const fn of other[t] || []) fn({detail})
    },
    followed: [],
  }
  return win
}

// LiveSocket stand-in. Its bubble-phase window click handler mirrors
// live_socket.js:978-1000: when disconnected it returns without
// preventDefault (so the browser follows the href); when connected it
// prevents and navigates.
function fakeLiveSocket(win) {
  const ls = {
    connected: false,
    navs: [],
    redirects: [],
    isConnected() {
      return this.connected
    },
    historyRedirect(e, href, linkState, flash, targetEl) {
      if (!this.connected) return this.redirects.push(href)
      this.navs.push({kind: "redirect", href, linkState, targetEl})
    },
    pushHistoryPatch(e, href, linkState, targetEl) {
      if (!this.connected) return this.redirects.push(href)
      this.navs.push({kind: "patch", href, linkState, targetEl})
    },
  }
  win.addEventListener("click", (e) => {
    const a = e.target.closest("a[data-phx-link]")
    if (!a || !ls.connected) return
    e.preventDefault()
    e.stopImmediatePropagation()
    const type = a.getAttribute("data-phx-link")
    if (type === "patch") ls.pushHistoryPatch(e, a.getAttribute("href"), "push", a)
    else ls.historyRedirect(e, a.getAttribute("href"), "push", null, a)
  })
  return ls
}

function fakeClock() {
  const timers = []
  return {
    setTimer: (fn, ms) => {
      const t = {fn, ms, cleared: false}
      timers.push(t)
      return t
    },
    clearTimer: (t) => {
      if (t) t.cleared = true
    },
    run() {
      for (const t of timers.splice(0)) if (!t.cleared) t.fn()
    },
    armed: () => timers.filter((t) => !t.cleared),
  }
}

function page() {
  const doc = fakeDoc()
  const main = doc.body.appendChild(new El(doc, "div", {attrs: {"data-phx-main": ""}}))
  const nav = main.appendChild(new El(doc, "nav", {cls: ["bottom-nav"]}))
  const tab = (key, label, type, active = false) =>
    nav.appendChild(
      new El(doc, "a", {
        cls: ["bottom-nav-tab", ...(active ? ["bottom-nav-tab--active"] : [])],
        attrs: {href: `/${key}`, "data-phx-link": type, "data-phx-link-state": "push", "data-nav-label": label},
      }),
    )
  const chat = tab("chat", "Chat", "redirect", true)
  const tasks = tab("tasks", "Tasks", "redirect")
  const meetings = tab("meetings", "Meetings", "redirect")
  const files = tab("files", "Files", "patch")
  const icon = tasks.appendChild(new El(doc, "span", {cls: ["bottom-nav-icon"]}))
  const inApp = main.appendChild(new El(doc, "a", {attrs: {href: "/tasks/abc", "data-in-app-link": "path"}}))
  const external = main.appendChild(new El(doc, "a", {attrs: {href: "https://example.org/x", "data-phx-link": "redirect"}}))
  return {doc, main, chat, tasks, meetings, files, icon, inApp, external}
}

function setConnected(t, up) {
  t.ls.connected = up
  if (up) t.p.main.classList.add("phx-connected")
  else t.p.main.classList.remove("phx-connected")
}

function setup() {
  const p = page()
  const win = fakeWin(p.doc)
  const clock = fakeClock()
  const t = {p, win, clock, ls: null, navPending: null, offline: null, hooks: []}
  // app.js order: offline_nav before the LiveSocket and nav_pending.
  t.offline = installOfflineNav({
    liveSocket: () => t.ls,
    win,
    doc: p.doc,
    setTimer: clock.setTimer,
    onHold: (el) => t.navPending.hold(el),
    onReplay: (el) => t.navPending.arm(el),
    onDrop: (el) => t.navPending.release(el),
  })
  t.ls = fakeLiveSocket(win)
  t.navPending = installNavPending({
    win,
    doc: p.doc,
    setTimer: clock.setTimer,
    clearTimer: clock.clearTimer,
    showToast: (m) => t.hooks.push(["toast", m]),
    dismissToast: () => {},
  })
  installInAppLinks(t.ls, p.doc, win, {
    openImageLayer: vi.fn(),
    holdIfDisconnected: (e, a, path) => t.offline.holdIfDisconnected(e, a, path),
  })
  setConnected(t, true)
  return t
}

// Anything that would have left the page while disconnected.
const leftPage = (t) => [...t.win.followed, ...t.ls.redirects, ...t.win.location.assign.mock.calls]

describe("offline_nav", () => {
  let t
  beforeEach(() => {
    t = setup()
  })

  it("a tap while disconnected is prevented and makes no location change", () => {
    setConnected(t, false)
    const e = t.win.click(t.p.icon)
    expect(e.defaultPrevented).toBe(true)
    expect(leftPage(t)).toEqual([])
    expect(t.ls.navs).toEqual([])
    expect(t.offline.held().href).toBe("https://app.test/tasks")
  })

  it("holds while the socket is up but the main view has not rejoined yet", () => {
    t.ls.connected = true
    t.p.main.classList.remove("phx-connected")
    const e = t.win.click(t.p.tasks)
    expect(e.defaultPrevented).toBe(true)
    expect(leftPage(t)).toEqual([])
    expect(t.ls.navs).toEqual([])
  })

  it("three taps hold only the last", () => {
    setConnected(t, false)
    t.win.click(t.p.tasks)
    t.win.click(t.p.meetings)
    t.win.click(t.p.files)
    expect(leftPage(t)).toEqual([])
    expect(t.offline.held().anchor).toBe(t.p.files)
    // Only the last tab is marked pending.
    expect(t.p.doc.querySelectorAll("[data-nav-pending]")).toEqual([t.p.files])

    setConnected(t, true)
    t.win.fire("phx:page-loading-stop", {kind: "initial"})
    t.clock.run()
    expect(t.ls.navs).toEqual([{kind: "patch", href: "https://app.test/files", linkState: "push", targetEl: t.p.files}])
  })

  it("replays the held navigation exactly once after the rejoin", () => {
    setConnected(t, false)
    t.win.click(t.p.tasks)
    // A page-loading-stop while still down replays nothing.
    t.win.fire("phx:page-loading-stop", {kind: "error"})
    t.clock.run()
    expect(t.ls.navs).toEqual([])

    setConnected(t, true)
    t.win.fire("phx:page-loading-stop", {kind: "initial"})
    t.win.fire("phx:page-loading-stop", {kind: "initial"})
    t.clock.run()
    t.win.fire("phx:page-loading-stop", {kind: "redirect"})
    t.clock.run()
    expect(t.ls.navs).toEqual([{kind: "redirect", href: "https://app.test/tasks", linkState: "push", targetEl: t.p.tasks}])
    expect(t.offline.held()).toBe(null)
    expect(leftPage(t)).toEqual([])
  })

  it("a connected tap passes through untouched", () => {
    const e = t.win.click(t.p.tasks)
    expect(t.offline.held()).toBe(null)
    // LiveView's own handler prevented and navigated; nav_pending armed its timer.
    expect(e.defaultPrevented).toBe(true)
    expect(t.ls.navs).toEqual([{kind: "redirect", href: "/tasks", linkState: "push", targetEl: t.p.tasks}])
    expect(t.p.tasks.hasAttribute("data-nav-pending")).toBe(true)
    expect(t.clock.armed()).toHaveLength(1)
  })

  it("leaves modified, new-tab and external taps alone", () => {
    setConnected(t, false)
    for (const extra of [{metaKey: true}, {ctrlKey: true}, {shiftKey: true}, {button: 1}]) {
      const e = t.win.click(t.p.tasks, extra)
      expect(e.defaultPrevented).toBe(false)
    }
    t.p.meetings.setAttribute("target", "_blank")
    expect(t.win.click(t.p.meetings).defaultPrevented).toBe(false)
    expect(t.win.click(t.p.external).defaultPrevented).toBe(false)
    expect(t.offline.held()).toBe(null)
  })

  it("leaves links alone on a page with no main LiveView", () => {
    t.p.main.removeAttribute("data-phx-main")
    t.ls.connected = false
    expect(t.win.click(t.p.tasks).defaultPrevented).toBe(false)
    expect(t.offline.held()).toBe(null)
  })

  it("holds an in-app link instead of letting historyRedirect do a full load, then replays it", () => {
    setConnected(t, false)
    const e = t.win.click(t.p.inApp)
    expect(e.defaultPrevented).toBe(true)
    expect(leftPage(t)).toEqual([])
    setConnected(t, true)
    t.win.fire("phx:page-loading-stop", {kind: "initial"})
    t.clock.run()
    expect(t.ls.navs).toEqual([{kind: "redirect", href: "/tasks/abc", linkState: "push", targetEl: t.p.inApp}])
  })

  it("in_app_links holds on its own when the capture listener did not run", () => {
    t.offline.dispose()
    // A fresh offline_nav with no click listener in play: drive in_app_links directly.
    const holds = []
    const doc = fakeDoc()
    let onClick
    doc.addEventListener = (_t, fn) => {
      onClick = fn
    }
    const ls = {historyRedirect: vi.fn()}
    const win = {location: {href: "https://app.test/chat", origin: "https://app.test"}}
    installInAppLinks(ls, doc, win, {holdIfDisconnected: (e, a, path) => holds.push(path) > 0})
    const anchor = t.p.inApp
    const e = {target: anchor, button: 0, preventDefault: vi.fn(), stopPropagation: vi.fn()}
    onClick(e)
    expect(holds).toEqual(["/tasks/abc"])
    expect(ls.historyRedirect).not.toHaveBeenCalled()
  })
})

describe("nav_pending with a held tap", () => {
  let t
  beforeEach(() => {
    t = setup()
  })

  it("stays pending with no timeout while held, and the 8 s timeout starts at the replay", () => {
    setConnected(t, false)
    t.win.click(t.p.tasks)
    expect(t.p.tasks.hasAttribute("data-nav-pending")).toBe(true)
    expect(t.p.chat.hasAttribute("data-nav-yielded")).toBe(true)
    expect(t.clock.armed()).toEqual([])
    // A long outage: nothing rolls back, no toast.
    for (let i = 0; i < 10; i++) t.clock.run()
    expect(t.hooks).toEqual([])
    expect(t.p.tasks.hasAttribute("data-nav-pending")).toBe(true)

    setConnected(t, true)
    t.win.fire("phx:page-loading-stop", {kind: "initial"})
    t.clock.run() // the replay
    const armed = t.clock.armed()
    expect(armed).toHaveLength(1)
    expect(armed[0].ms).toBe(8000)
  })

  it("a superseded held tap is released and the later one is marked", () => {
    setConnected(t, false)
    t.win.click(t.p.tasks)
    t.win.click(t.p.meetings)
    expect(t.p.tasks.hasAttribute("data-nav-pending")).toBe(false)
    expect(t.p.meetings.hasAttribute("data-nav-pending")).toBe(true)
  })
})

describe("offline_nav: phx-click JS navigate/patch", () => {
  let t, navBtn, navIcon, mixedPatch, clientOnly, pushAndNav
  beforeEach(() => {
    t = setup()
    const doc = t.p.doc
    const btn = (value) => t.p.main.appendChild(new El(doc, "button", {attrs: {"phx-click": value}}))
    navBtn = btn(JSON.stringify([["navigate", {href: "/tasks/abc"}]]))
    navIcon = navBtn.appendChild(new El(doc, "span", {cls: ["hero-arrow-right"]}))
    mixedPatch = btn(JSON.stringify([["hide", {to: "#menu"}], ["patch", {href: "/chat/b?tab=files", replace: true}]]))
    clientOnly = btn(JSON.stringify([["toggle", {to: "#menu"}], ["add_class", {names: ["open"]}]]))
    pushAndNav = btn(JSON.stringify([["push", {event: "save"}], ["navigate", {href: "/tasks"}]]))
    // LiveView's own click binding runs the command list: exec_navigate and
    // exec_patch call historyRedirect / pushHistoryPatch, which do a full
    // load (recorded in ls.redirects) while disconnected.
    t.win.addEventListener("click", (e) => {
      const el = e.target.closest("[phx-click]")
      if (!el) return
      for (const [kind, args] of JSON.parse(el.getAttribute("phx-click"))) {
        if (kind === "navigate") t.ls.historyRedirect(e, args.href, args.replace ? "replace" : "push", null, el)
        if (kind === "patch") t.ls.pushHistoryPatch(e, args.href, args.replace ? "replace" : "push", el)
      }
    })
  })

  const rejoin = () => {
    setConnected(t, true)
    t.win.fire("phx:page-loading-stop", {kind: "initial"})
    t.clock.run()
  }

  it("a navigate in a command list is held while disconnected and replayed once after the rejoin", () => {
    setConnected(t, false)
    const e = t.win.click(navBtn)
    expect(e.defaultPrevented).toBe(true)
    expect(leftPage(t)).toEqual([])
    rejoin()
    t.win.fire("phx:page-loading-stop", {kind: "redirect"})
    t.clock.run()
    expect(t.ls.navs).toEqual([{kind: "redirect", href: "https://app.test/tasks/abc", linkState: "push", targetEl: navBtn}])
  })

  it("a patch in a mixed list is held and replayed through pushHistoryPatch with its replace state", () => {
    setConnected(t, false)
    expect(t.win.click(mixedPatch).defaultPrevented).toBe(true)
    expect(leftPage(t)).toEqual([])
    rejoin()
    expect(t.ls.navs).toEqual([{kind: "patch", href: "https://app.test/chat/b?tab=files", linkState: "replace", targetEl: mixedPatch}])
  })

  it("a click on a child inside a phx-click navigate button is held", () => {
    setConnected(t, false)
    expect(t.win.click(navIcon).defaultPrevented).toBe(true)
    expect(leftPage(t)).toEqual([])
    expect(t.offline.held().anchor).toBe(navBtn)
  })

  it("the last tap wins across links and JS navigations", () => {
    setConnected(t, false)
    t.win.click(navBtn)
    t.win.click(t.p.meetings)
    rejoin()
    expect(t.ls.navs.map((n) => n.href)).toEqual(["https://app.test/meetings"])
  })

  it("pure client ops are not held, and a list that also pushes is left to offline_guard", () => {
    setConnected(t, false)
    expect(t.win.click(clientOnly).defaultPrevented).toBe(false)
    expect(t.offline.held()).toBe(null)
    t.win.click(pushAndNav)
    expect(t.offline.held()).toBe(null)
  })

  it("a connected JS navigate passes through untouched", () => {
    const e = t.win.click(navBtn)
    expect(e.defaultPrevented).toBe(false)
    expect(t.offline.held()).toBe(null)
    expect(t.ls.navs).toEqual([{kind: "redirect", href: "/tasks/abc", linkState: "push", targetEl: navBtn}])
  })
})
