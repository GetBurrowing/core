import { describe, it, expect } from "vitest"
import { installVoiceFocus } from "../../js/lib/voice_focus.js"

/**
 * The Voice tab's focus rule (task 01a23353 stages 4-5): focus moves to the
 * selector the server names when the control that held it was removed, and
 * onto the mic on entering V0 when nothing holds focus.
 *
 * A tiny fake DOM: elements are plain objects; `focus()` sets
 * `activeElement` and fires `focusin`; removing the focused element drops
 * focus to `body`, as a browser does. `requestAnimationFrame` is a manual
 * queue so the test decides when the frame runs.
 */
function fakeDom() {
  const listeners = { window: {}, document: {} }
  const on = (bag, type, fn) => (bag[type] = bag[type] || []).push(fn)
  const fire = (bag, type, ev) => (bag[type] || []).forEach(fn => fn(ev))
  const elements = new Map()
  const body = { id: "BODY" }

  const doc = {
    body,
    activeElement: body,
    addEventListener: (type, fn) => on(listeners.document, type, fn),
    click: el => fire(listeners.document, "click", { target: el }),
    querySelector: selector => elements.get(selector) || null
  }

  const win = {
    addEventListener: (type, fn) => on(listeners.window, type, fn),
    push: selector => fire(listeners.window, "phx:voice_focus", { detail: { selector } })
  }

  const add = (selector, inState) => {
    const el = {
      id: selector.slice(1),
      focus() {
        doc.activeElement = el
        fire(listeners.document, "focusin", { target: el })
      },
      closest: sel => (sel === "#voice-state" && inState ? {} : null)
    }
    elements.set(selector, el)
    return el
  }

  const remove = selector => {
    const el = elements.get(selector)
    elements.delete(selector)
    if (doc.activeElement === el) doc.activeElement = body
  }

  const frames = []
  const raf = cb => frames.push(cb)
  const runFrames = () => frames.splice(0).forEach(cb => cb())

  return { doc, win, add, remove, raf, runFrames }
}

describe("voice focus", () => {
  it("V4 Try again with a fast check: two events in one frame land focus on the heading", () => {
    const dom = fakeDom()
    installVoiceFocus({ win: dom.win, doc: dom.doc, raf: dom.raf })

    // V4: Try again holds focus.
    const tryAgain = dom.add("#voice-try-again", true)
    tryAgain.focus()

    // Pressed: V1 replaces the state block, the button is gone.
    dom.remove("#voice-try-again")
    dom.add("#voice-status", true)
    dom.win.push("#voice-status")

    // The check answers before the frame runs: V4 again.
    dom.remove("#voice-status")
    dom.add("#voice-state-heading", true)
    dom.win.push("#voice-state-heading")

    dom.runFrames()
    expect(dom.doc.activeElement.id).toBe("voice-state-heading")
  })

  it("a press on Try again in a window without focus still moves focus to the heading", () => {
    const dom = fakeDom()
    installVoiceFocus({ win: dom.win, doc: dom.doc, raf: dom.raf })

    // No focusin: the window does not hold system focus. The press lands.
    const tryAgain = dom.add("#voice-try-again", true)
    dom.doc.click(tryAgain)

    dom.remove("#voice-try-again")
    dom.add("#voice-status", true)
    dom.win.push("#voice-status")
    dom.remove("#voice-status")
    dom.add("#voice-state-heading", true)
    dom.win.push("#voice-state-heading")

    dom.runFrames()
    expect(dom.doc.activeElement.id).toBe("voice-state-heading")
  })

  it("in a window without focus, a second Try again after the first still lands on the heading", () => {
    const dom = fakeDom()
    // No focusin at all: the window does not hold system focus.
    const addListener = dom.doc.addEventListener
    dom.doc.addEventListener = (type, fn) => (type === "focusin" ? null : addListener(type, fn))
    installVoiceFocus({ win: dom.win, doc: dom.doc, raf: dom.raf })

    for (let round = 0; round < 2; round++) {
      const tryAgain = dom.add("#voice-try-again", true)
      tryAgain.focus()
      dom.doc.click(tryAgain)
      dom.remove("#voice-state-heading")
      dom.remove("#voice-try-again")
      dom.add("#voice-status", true)
      dom.win.push("#voice-status")
      dom.runFrames()
      dom.remove("#voice-status")
      dom.add("#voice-state-heading", true)
      dom.add("#voice-try-again", true)
      dom.win.push("#voice-state-heading")
      dom.runFrames()
      expect(dom.doc.activeElement.id).toBe("voice-state-heading")
    }
  })

  it("entering V0 with nothing focused puts focus on the mic", () => {
    const dom = fakeDom()
    installVoiceFocus({ win: dom.win, doc: dom.doc, raf: dom.raf })
    dom.add("#mic", false)

    dom.win.push("#mic")
    dom.runFrames()

    expect(dom.doc.activeElement.id).toBe("mic")
  })

  it("focus held outside the state block stays put", () => {
    const dom = fakeDom()
    installVoiceFocus({ win: dom.win, doc: dom.doc, raf: dom.raf })
    const pill = dom.add("#partner-pill", false)
    dom.add("#voice-state-heading", true)
    pill.focus()

    dom.win.push("#voice-state-heading")
    dom.runFrames()

    expect(dom.doc.activeElement.id).toBe("partner-pill")
  })
})
