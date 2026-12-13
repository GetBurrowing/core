import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import FlashAutoDismiss, { FLASH_DISMISS_MS } from "../../js/hooks/flash_auto_dismiss.js"

/**
 * A server flash clears itself (task 01a23377 stage 2): after the delay
 * the hook runs the container's own phx-click (lv:clear-flash + hide), the
 * same command the close control uses. Hover or focus holds it; a new
 * message starts the delay again.
 */

const CLICK = '[["push",{"event":"lv:clear-flash","value":{"key":"error"}}]]'

function fakeFlash(text = "Event is no longer available.") {
  const listeners = {}
  const el = {
    textContent: text,
    hidden: false,
    getAttribute: (name) => (name === "phx-click" ? CLICK : null),
    addEventListener: (type, fn) => (listeners[type] = fn),
    removeEventListener: (type) => delete listeners[type],
    contains: () => false,
  }
  const h = Object.create(FlashAutoDismiss)
  h.el = el
  h.ran = []
  h.liveSocket = { execJS: (target, cmd) => h.ran.push([target, cmd]) }
  return { h, el, fire: (type, e = {}) => listeners[type](e) }
}

describe("FlashAutoDismiss", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  it("auto-dismisses after the delay and not while hovered", () => {
    expect(FLASH_DISMISS_MS).toBeGreaterThanOrEqual(5000)
    expect(FLASH_DISMISS_MS).toBeLessThanOrEqual(8000)

    const { h, el, fire } = fakeFlash()
    h.mounted()
    vi.advanceTimersByTime(FLASH_DISMISS_MS - 1)
    expect(h.ran).toEqual([])
    vi.advanceTimersByTime(1)
    expect(h.ran).toEqual([[el, CLICK]])

    // Hovered: held open past the delay, then the delay runs again on leave.
    const b = fakeFlash()
    b.h.mounted()
    b.fire("mouseenter")
    vi.advanceTimersByTime(FLASH_DISMISS_MS * 3)
    expect(b.h.ran).toEqual([])
    b.fire("mouseleave")
    vi.advanceTimersByTime(FLASH_DISMISS_MS)
    expect(b.h.ran.length).toBe(1)
  })

  it("holds while focus is inside and re-arms when the message changes", () => {
    const { h, el, fire } = fakeFlash()
    h.mounted()
    fire("focusin")
    vi.advanceTimersByTime(FLASH_DISMISS_MS * 2)
    expect(h.ran).toEqual([])
    fire("focusout", { relatedTarget: null })
    vi.advanceTimersByTime(FLASH_DISMISS_MS - 1000)
    el.textContent = "Another message"
    h.updated()
    vi.advanceTimersByTime(FLASH_DISMISS_MS - 1)
    expect(h.ran).toEqual([])
    vi.advanceTimersByTime(1)
    expect(h.ran.length).toBe(1)
  })

  it("a patch with the same message keeps the running delay; destroyed clears it", () => {
    const { h } = fakeFlash()
    h.mounted()
    vi.advanceTimersByTime(FLASH_DISMISS_MS - 10)
    h.updated()
    vi.advanceTimersByTime(10)
    expect(h.ran.length).toBe(1)

    const b = fakeFlash()
    b.h.mounted()
    b.h.destroyed()
    vi.advanceTimersByTime(FLASH_DISMISS_MS * 2)
    expect(b.h.ran).toEqual([])
  })
})
