import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import { openLayer, openLayerCount, __resetForTests } from "../../js/lib/dismissable_overlay.js"
import { attach, WAIT_MS, WAIT_TRIES } from "../../js/lib/call_view_layer.js"
import * as island from "../../js/call_view_layer_island.js"

// Task 01a2ba9f stage 4: the phone call view is one dismissable layer. Back
// MINIMIZES the call (the server's `call_view_minimize`), it never leaves the
// chat; the view's own "Chat" minimizes on the server and the layer then
// drops its own history entry without a second push.

function fakeWindow({ phone = true, search = "" } = {}) {
  const listeners = {}
  const w = {
    location: { href: `https://app.test/chat/general${search}`, search },
    history: {
      state: { type: "patch", id: "phx-1", position: 3 },
      pushState: vi.fn((state) => {
        w.history.state = state
      }),
      back: vi.fn(),
    },
    matchMedia: vi.fn((q) => ({ matches: phone && q === "(max-width: 1023.98px)" })),
    CustomEvent: class {
      constructor(type, init = {}) {
        this.type = type
        this.bubbles = !!init.bubbles
      }
    },
    addEventListener: (type, fn) => (listeners[type] ||= []).push(fn),
    removeEventListener: (type, fn) => {
      listeners[type] = (listeners[type] || []).filter((l) => l !== fn)
    },
    fire(type, event = {}) {
      for (const fn of [...(listeners[type] || [])]) fn({ type, ...event })
    },
  }
  return w
}

function fakeOverlay(open) {
  const attrs = { "data-call-view-open": String(open) }
  const minimize = { focus: vi.fn() }
  const el = {
    isConnected: true,
    style: {},
    events: [],
    getAttribute: (k) => attrs[k] ?? null,
    setAttribute: (k, v) => (attrs[k] = String(v)),
    querySelector: (sel) => (sel === '[data-role="quickmeet-minimize"]' ? minimize : null),
    dispatchEvent: (e) => el.events.push(e.type),
  }
  return { el, minimize }
}

function fakeHook(el) {
  return { el, pushes: [], pushEvent(e, p) { this.pushes.push([e, p]) } }
}

describe("call view layer", () => {
  let win, prev

  beforeEach(() => {
    __resetForTests()
    prev = globalThis.window
    win = fakeWindow()
    globalThis.window = win
    vi.useFakeTimers()
  })

  afterEach(() => {
    __resetForTests()
    globalThis.window = prev
    vi.useRealTimers()
  })

  it("an open view below lg is one layer with one history entry at the same url", () => {
    const { el, minimize } = fakeOverlay(true)
    attach(fakeHook(el), openLayer, win)
    expect(openLayerCount()).toBe(1)
    expect(win.history.pushState).toHaveBeenCalledTimes(1)
    expect(win.history.pushState.mock.calls[0][2]).toBe(win.location.href)
    expect(minimize.focus).toHaveBeenCalled()
  })

  it("back pops the call layer, not the route: it minimizes on the server", () => {
    const { el } = fakeOverlay(true)
    const hook = fakeHook(el)
    attach(hook, openLayer, win)
    const href = win.location.href

    win.fire("popstate")

    expect(openLayerCount()).toBe(0)
    expect(hook.pushes).toEqual([["call_view_minimize", {}]])
    expect(el.events).toEqual(["meeting-presence:minimized"])
    // The entry was the layer's own and is already gone: no second back.
    expect(win.history.back).not.toHaveBeenCalled()
    expect(win.location.href).toBe(href)

    // The server's answer hides the view: nothing more happens.
    el.setAttribute("data-call-view-open", "false")
    hook.updated()
    expect(hook.pushes.length).toBe(1)
    expect(win.history.back).not.toHaveBeenCalled()
  })

  it("Escape minimizes too", () => {
    const { el } = fakeOverlay(true)
    const hook = fakeHook(el)
    attach(hook, openLayer, win)
    win.fire("keydown", { key: "Escape", preventDefault() {}, stopImmediatePropagation() {} })
    expect(hook.pushes).toEqual([["call_view_minimize", {}]])
  })

  it("the view's own Chat: the server hides it, the layer drops its entry without pushing again", () => {
    const { el } = fakeOverlay(true)
    const hook = fakeHook(el)
    attach(hook, openLayer, win)

    // phx-click already pushed call_view_minimize; the server re-renders.
    el.setAttribute("data-call-view-open", "false")
    hook.updated()

    expect(openLayerCount()).toBe(0)
    expect(hook.pushes).toEqual([])
    expect(win.history.back).toHaveBeenCalledTimes(1)
  })

  it("reopening after a minimize opens a fresh layer", () => {
    const { el } = fakeOverlay(true)
    const hook = fakeHook(el)
    attach(hook, openLayer, win)
    win.fire("popstate")
    el.setAttribute("data-call-view-open", "false")
    hook.updated()
    el.setAttribute("data-call-view-open", "true")
    hook.updated()
    expect(openLayerCount()).toBe(1)
    expect(win.history.pushState).toHaveBeenCalledTimes(2)
  })

  it("at lg and up nothing is registered: the rail is not an overlay", () => {
    win = fakeWindow({ phone: false })
    globalThis.window = win
    const { el } = fakeOverlay(true)
    attach(fakeHook(el), openLayer, win)
    expect(openLayerCount()).toBe(0)
    expect(win.history.pushState).not.toHaveBeenCalled()
  })

  it("a minimized view registers nothing", () => {
    const { el } = fakeOverlay(false)
    attach(fakeHook(el), openLayer, win)
    expect(openLayerCount()).toBe(0)
  })

  it("?call=open: the layer's entry waits for the server's replace patch", () => {
    win = fakeWindow({ search: "?call=open" })
    globalThis.window = win
    const { el } = fakeOverlay(true)
    attach(fakeHook(el), openLayer, win)
    expect(win.history.pushState).not.toHaveBeenCalled()

    vi.advanceTimersByTime(WAIT_MS * 3)
    expect(win.history.pushState).not.toHaveBeenCalled()

    // LiveView's replace patch strips the parameter.
    win.location.search = ""
    win.location.href = "https://app.test/chat/general"
    vi.advanceTimersByTime(WAIT_MS)
    expect(openLayerCount()).toBe(1)
    expect(win.history.pushState.mock.calls[0][2]).toBe("https://app.test/chat/general")
  })

  it("a parameter that never goes still gets a layer after the wait", () => {
    win = fakeWindow({ search: "?call=open" })
    globalThis.window = win
    const { el } = fakeOverlay(true)
    attach(fakeHook(el), openLayer, win)
    vi.advanceTimersByTime(WAIT_MS * (WAIT_TRIES + 1))
    expect(openLayerCount()).toBe(1)
  })

  it("leaving the call (element destroyed in place) consumes the layer's entry, without a minimize", () => {
    const { el } = fakeOverlay(true)
    const hook = fakeHook(el)
    attach(hook, openLayer, win)
    hook.destroyed()
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).toHaveBeenCalledTimes(1)
    expect(hook.pushes).toEqual([])
  })

  it("a navigation away only forgets the layer: going back would undo it", () => {
    const { el } = fakeOverlay(true)
    const hook = fakeHook(el)
    attach(hook, openLayer, win)
    win.location.href = "https://app.test/tasks"
    hook.destroyed()
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).not.toHaveBeenCalled()
    expect(hook.pushes).toEqual([])
  })

  it("an element already gone when the island lands does nothing", () => {
    const { el } = fakeOverlay(true)
    el.isConnected = false
    expect(attach(fakeHook(el), openLayer, win)).toBe(null)
    expect(openLayerCount()).toBe(0)
  })

  it("the island exposes attach for the loader", () => {
    expect(island.attach).toBe(attach)
  })
})
