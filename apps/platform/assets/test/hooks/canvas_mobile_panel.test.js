import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import CanvasMobilePanel, { PHONE_QUERY, CLOSE_SELECTOR } from "../../js/hooks/canvas_mobile_panel.js"
import { openLayer, openLayerCount, __resetForTests } from "../../js/lib/dismissable_overlay.js"

/**
 * CanvasMobilePanel (task 01a2ba1f stage 2): the phone Live Canvas panel in
 * chat gets one history entry below lg, so back closes the panel and nothing
 * else; Close consumes that entry once; a navigation that destroys the panel
 * releases it without history.back(). From lg up nothing happens.
 *
 * Also guards the app.css rule that raises .bottom-nav above the panel.
 */

function fakeWindow({ phone }) {
  const listeners = {}
  const w = {
    location: { href: "https://app.test/chat/general" },
    history: {
      state: null,
      pushState: vi.fn((state) => {
        w.history.state = state
      }),
      back: vi.fn(),
    },
    matchMedia: vi.fn((q) => ({ matches: q === PHONE_QUERY ? phone : false })),
    addEventListener: (type, fn) => (listeners[type] ||= []).push(fn),
    removeEventListener: (type, fn) => {
      listeners[type] = (listeners[type] || []).filter((l) => l !== fn)
    },
    fire(type, event = {}) {
      for (const fn of [...(listeners[type] || [])]) fn({ type, ...event })
    },
    count(type) {
      return (listeners[type] || []).length
    },
  }
  return w
}

function fakeButton() {
  const listeners = {}
  return {
    focused: 0,
    focus() {
      this.focused += 1
    },
    addEventListener: (type, fn) => (listeners[type] ||= []).push(fn),
    removeEventListener: (type, fn) => {
      listeners[type] = (listeners[type] || []).filter((l) => l !== fn)
    },
    click() {
      for (const fn of [...(listeners.click || [])]) fn({ type: "click" })
    },
    listenerCount: () => (listeners.click || []).length,
  }
}

function mountHook() {
  const button = fakeButton()
  const el = {
    id: "canvas-mobile-overlay",
    querySelector: (sel) => (sel === CLOSE_SELECTOR ? button : null),
  }
  const hook = Object.create(CanvasMobilePanel)
  hook.el = el
  hook.pushEvent = vi.fn()
  hook.mounted()
  return { hook, button }
}

let priorWindow, priorDocument, win

function useWindow(phone) {
  win = fakeWindow({ phone })
  globalThis.window = win
}

beforeEach(() => {
  priorWindow = globalThis.window
  priorDocument = globalThis.document
  globalThis.document = { activeElement: null, body: {} }
  __resetForTests()
})

afterEach(() => {
  __resetForTests()
  globalThis.window = priorWindow
  globalThis.document = priorDocument
})

describe("CanvasMobilePanel on a phone", () => {
  beforeEach(() => useWindow(true))

  it("mounting pushes exactly one history entry at the same url", () => {
    mountHook()
    expect(win.matchMedia).toHaveBeenCalledWith("(max-width: 1023.98px)")
    expect(openLayerCount()).toBe(1)
    expect(win.history.pushState).toHaveBeenCalledTimes(1)
    expect(win.history.pushState.mock.calls[0][2]).toBe("https://app.test/chat/general")
  })

  it("browser back (popstate) pushes canvas_close once and goes back no further", () => {
    const { hook } = mountHook()
    win.fire("popstate")
    expect(hook.pushEvent).toHaveBeenCalledTimes(1)
    expect(hook.pushEvent).toHaveBeenCalledWith("canvas_close", {})
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).not.toHaveBeenCalled()
  })

  it("Close closes through the handle: one history.back(), no second canvas_close (phx-click sends it)", () => {
    const { hook, button } = mountHook()
    button.click()
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).toHaveBeenCalledTimes(1)
    expect(hook.pushEvent).not.toHaveBeenCalled()
    // The echo of that back() is consumed: it closes nothing else.
    const other = vi.fn()
    win.fire("popstate")
    openLayer({ el: {}, onClose: other })
    expect(other).not.toHaveBeenCalled()
  })

  it("Escape closes the panel as the top layer and pushes canvas_close", () => {
    const { hook } = mountHook()
    win.fire("keydown", { key: "Escape", preventDefault() {}, stopImmediatePropagation() {} })
    expect(hook.pushEvent).toHaveBeenCalledWith("canvas_close", {})
    expect(win.history.back).toHaveBeenCalledTimes(1)
  })

  it("focus moves to Close on open", () => {
    const { button } = mountHook()
    expect(button.focused).toBe(1)
  })

  it("server-side close after Close (destroyed) does not go back again", () => {
    const { hook, button } = mountHook()
    button.click()
    hook.destroyed()
    expect(win.history.back).toHaveBeenCalledTimes(1)
    expect(button.listenerCount()).toBe(0)
  })

  it("bottom-bar navigation while open (destroyed without a close) releases: no back(), no canvas_close", () => {
    // Moore's case 1: a tab tap navigates away; the panel's element goes with
    // the old view. A back() here would undo the navigation.
    const { hook, button } = mountHook()
    hook.destroyed()
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).not.toHaveBeenCalled()
    expect(hook.pushEvent).not.toHaveBeenCalled()
    expect(button.listenerCount()).toBe(0)
    // A later popstate (back from the new page) closes no stale panel layer.
    win.fire("popstate")
    expect(hook.pushEvent).not.toHaveBeenCalled()
  })
})

describe("CanvasMobilePanel from lg up (desktop back unchanged)", () => {
  beforeEach(() => useWindow(false))

  it("opens no layer, pushes no history and binds nothing", () => {
    const { hook, button } = mountHook()
    expect(openLayerCount()).toBe(0)
    expect(win.history.pushState).not.toHaveBeenCalled()
    expect(win.count("popstate")).toBe(0)
    expect(button.listenerCount()).toBe(0)
    win.fire("popstate")
    expect(hook.pushEvent).not.toHaveBeenCalled()
    hook.destroyed()
    expect(win.history.back).not.toHaveBeenCalled()
  })
})

describe("app.css: the bottom nav stays above the phone canvas panel", () => {
  const here = path.dirname(fileURLToPath(import.meta.url))
  const css = fs
    .readFileSync(path.resolve(here, "../../css/app.css"), "utf8")
    .replace(/\/\*[\s\S]*?\*\//g, "")

  it("raises .bottom-nav above z-50 while #canvas-mobile-overlay exists, at phone widths only", () => {
    const m = css.match(
      /@media\s*\(max-width:\s*1023\.98px\)\s*\{\s*:root:has\(#canvas-mobile-overlay\)\s+\.bottom-nav\s*\{\s*z-index:\s*(\d+);\s*\}\s*\}/,
    )
    expect(m).not.toBe(null)
    expect(Number(m[1])).toBeGreaterThan(50)
  })
})
