import { describe, it, expect, vi } from "vitest"
import { ENTER_SENDS_SUGGESTION, keyAction, SuggestionController } from "../../js/lib/compose_suggestion.js"
import * as island from "../../js/compose_suggestion_island.js"

/**
 * The composer's next-message suggestion (task 01a2b499). vitest runs in
 * plain node here (no jsdom), so the controller is driven through fake
 * elements that record listeners and attributes, and its `serialize` /
 * `hydrate` are the fakes' own text.
 */

function fakeEl() {
  const listeners = {}
  const attrs = {}
  const children = []
  const el = {
    text: "",
    children,
    listeners,
    dispatched: [],
    focused: false,
    addEventListener(type, fn, capture) {
      ;(listeners[type] ||= []).push({ fn, capture: !!capture })
    },
    removeEventListener(type, fn) {
      listeners[type] = (listeners[type] || []).filter((l) => l.fn !== fn)
    },
    dispatchEvent(event) {
      el.dispatched.push(event.type)
      for (const l of listeners[event.type] || []) l.fn(event)
      return true
    },
    setAttribute(name, value) {
      attrs[name] = String(value)
    },
    getAttribute(name) {
      return name in attrs ? attrs[name] : null
    },
    hasAttribute(name) {
      return name in attrs
    },
    removeAttribute(name) {
      delete attrs[name]
    },
    appendChild(child) {
      child.parentNode = el
      children.push(child)
    },
    removeChild(child) {
      const i = children.indexOf(child)
      if (i >= 0) children.splice(i, 1)
      child.parentNode = null
    },
    focus() {
      el.focused = true
    },
  }
  return el
}

function fakeDoc() {
  return {
    createElement() {
      const b = fakeEl()
      b.click = () => b.dispatchEvent({ type: "click", preventDefault() {} })
      return b
    },
  }
}

function setup({ coarse = false, enterSends } = {}) {
  const field = fakeEl()
  const host = fakeEl()
  const hydrate = vi.fn((el, text) => {
    el.text = text
  })
  const ctl = new SuggestionController(field, host, {
    serialize: (el) => el.text,
    hydrate,
    coarse,
    enterSends,
    doc: fakeDoc(),
    placeCaretAtEnd: () => {},
  }).attach()
  return { field, host, hydrate, ctl }
}

function key(k, extra = {}) {
  return {
    key: k,
    shiftKey: false,
    altKey: false,
    metaKey: false,
    ctrlKey: false,
    isComposing: false,
    defaultPrevented: false,
    stopped: false,
    preventDefault() {
      this.defaultPrevented = true
    },
    stopImmediatePropagation() {
      this.stopped = true
    },
    ...extra,
  }
}

// Fires `e` through the field's keydown listeners in DOM order (capture
// first), standing in for ComposeInput's own Enter handler with `after`.
function press(field, e, after) {
  const ls = field.listeners.keydown || []
  for (const l of ls.filter((l) => l.capture)) {
    l.fn(e)
    if (e.stopped) return e
  }
  if (after) after(e)
  return e
}

describe("keyAction", () => {
  const visible = { visible: true }

  it("Tab accepts; Shift+Tab and modified Tab do not", () => {
    expect(keyAction(key("Tab"), visible)).toBe("accept")
    expect(keyAction(key("Tab", { shiftKey: true }), visible)).toBe("none")
    expect(keyAction(key("Tab", { metaKey: true }), visible)).toBe("none")
  })

  it("the Enter switch is off: Enter never acts on a suggestion", () => {
    expect(ENTER_SENDS_SUGGESTION).toBe(false)
    expect(keyAction(key("Enter"), visible)).toBe("none")
    expect(keyAction(key("Enter", { metaKey: true }), visible)).toBe("none")
    expect(keyAction(key("Enter", { shiftKey: true }), visible)).toBe("none")
  })

  it("with the switch flipped on: Enter sends; Shift+Enter dismisses (a line break)", () => {
    const on = { visible: true, enterSends: true }
    expect(keyAction(key("Enter"), on)).toBe("send")
    expect(keyAction(key("Enter", { metaKey: true }), on)).toBe("send")
    expect(keyAction(key("Enter", { shiftKey: true }), on)).toBe("dismiss")
  })

  it("any other key, Escape and IME composition dismiss; bare modifiers do nothing", () => {
    expect(keyAction(key("a"), visible)).toBe("dismiss")
    expect(keyAction(key("Backspace"), visible)).toBe("dismiss")
    expect(keyAction(key("Escape"), visible)).toBe("dismiss")
    expect(keyAction(key("ArrowUp"), visible)).toBe("dismiss")
    expect(keyAction(key("a", { isComposing: true }), visible)).toBe("dismiss")
    expect(keyAction(key("Shift"), visible)).toBe("none")
    expect(keyAction(key("Meta"), visible)).toBe("none")
  })

  it("nothing at all while no suggestion is visible", () => {
    for (const k of ["Tab", "Enter", "a", "Escape"]) {
      expect(keyAction(key(k), { visible: false })).toBe("none")
    }
  })
})

describe("SuggestionController (fine pointer)", () => {
  it("paints ghost text through data-suggestion, only for a real suggestion", () => {
    const { field, ctl } = setup()
    ctl.set("On it!", "m1")
    expect(field.getAttribute("data-suggestion")).toBe("On it!")
    expect(ctl.visible()).toBe(true)

    ctl.set(null, null)
    expect(field.hasAttribute("data-suggestion")).toBe(false)
  })

  it("Tab puts the suggestion in the field, stops the event, and does not send", () => {
    const { field, hydrate, ctl } = setup()
    ctl.set("On it!", "m1")
    const composeInputEnter = vi.fn()

    const e = press(field, key("Tab"), composeInputEnter)

    expect(e.defaultPrevented).toBe(true)
    expect(e.stopped).toBe(true)
    expect(hydrate).toHaveBeenCalledWith(field, "On it!")
    expect(field.text).toBe("On it!")
    expect(field.dispatched).toContain("input")
    expect(field.focused).toBe(true)
    expect(composeInputEnter).not.toHaveBeenCalled()
    expect(field.hasAttribute("data-suggestion")).toBe(false)
  })

  it("Enter on the empty box with a suggestion showing sends nothing and inserts nothing", () => {
    const { field, hydrate, ctl } = setup()
    ctl.set("Noon works.", "m2")
    let sentText = null
    // ComposeInput's Enter: sends what is in the field, nothing when empty.
    const composeInputEnter = (e) => {
      if (e.key === "Enter" && field.text !== "") sentText = field.text
    }

    const e = press(field, key("Enter"), composeInputEnter)

    expect(sentText).toBe(null)
    expect(hydrate).not.toHaveBeenCalled()
    expect(field.text).toBe("")
    expect(field.dispatched).toEqual([])
    expect(e.defaultPrevented).toBe(false)
    // The suggestion is still on offer: Tab still takes it.
    expect(field.getAttribute("data-suggestion")).toBe("Noon works.")
    press(field, key("Tab"))
    expect(field.text).toBe("Noon works.")
  })

  it("switch flipped on: Enter on the empty field fills it and lets ComposeInput send it", () => {
    const { field, ctl } = setup({ enterSends: true })
    ctl.set("Noon works.", "m2")
    let sentText = null
    const composeInputEnter = (e) => {
      if (e.key === "Enter") sentText = field.text
    }

    const e = press(field, key("Enter"), composeInputEnter)

    expect(e.stopped).toBe(false)
    expect(e.defaultPrevented).toBe(false)
    expect(sentText).toBe("Noon works.")
    expect(field.dispatched).toContain("input")
  })

  it("Enter with text already typed does not touch the field", () => {
    const { field, hydrate, ctl } = setup()
    ctl.set("Noon works.", "m2")
    field.text = "my own words"

    expect(ctl.visible()).toBe(false)
    press(field, key("Enter"))
    expect(hydrate).not.toHaveBeenCalled()
    expect(field.text).toBe("my own words")
  })

  it("a field that serializes empty but is not :empty gets no Enter-send until it is cleared", () => {
    const { field, hydrate, ctl } = setup({ enterSends: true })
    let empty = false
    field.matches = (sel) => sel === ":empty" && empty
    field.firstChild = null

    // Not painted, nothing to clear: invisible, so Enter is ComposeInput's.
    ctl.set("Hidden?", "m3")
    expect(ctl.visible()).toBe(false)
    press(field, key("Enter"))
    expect(hydrate).not.toHaveBeenCalled()

    empty = true
    expect(ctl.visible()).toBe(true)
  })

  it("Enter with no suggestion is left entirely to ComposeInput", () => {
    const { field, hydrate } = setup()
    const after = vi.fn()
    const e = press(field, key("Enter"), after)
    expect(after).toHaveBeenCalled()
    expect(hydrate).not.toHaveBeenCalled()
    expect(field.dispatched).toEqual([])
    expect(e.defaultPrevented).toBe(false)
  })

  it("typing dismisses, and the same suggestion does not come back", () => {
    const { field, hydrate, ctl } = setup()
    ctl.set("On it!", "m1")

    const e = press(field, key("o"))
    expect(e.defaultPrevented).toBe(false)
    expect(field.hasAttribute("data-suggestion")).toBe(false)

    // The person deletes what they typed: the field is empty again, but a
    // dismissed suggestion stays dismissed, so Tab and Enter are ordinary.
    ctl.set("On it!", "m1")
    expect(field.hasAttribute("data-suggestion")).toBe(false)
    press(field, key("Tab"))
    expect(hydrate).not.toHaveBeenCalled()

    // A suggestion for a newer message shows again.
    ctl.set("Thanks!", "m2")
    expect(field.getAttribute("data-suggestion")).toBe("Thanks!")
  })

  it("Escape and paste dismiss", () => {
    const a = setup()
    a.ctl.set("On it!", "m1")
    press(a.field, key("Escape"))
    expect(a.field.hasAttribute("data-suggestion")).toBe(false)

    const b = setup()
    b.ctl.set("On it!", "m1")
    b.field.dispatchEvent({ type: "paste" })
    expect(b.field.hasAttribute("data-suggestion")).toBe(false)
  })

  it("input that leaves text in the field dismisses", () => {
    const { field, ctl } = setup()
    ctl.set("On it!", "m1")
    field.text = "x"
    field.dispatchEvent({ type: "input" })
    expect(field.hasAttribute("data-suggestion")).toBe(false)
  })

  it("detach removes every listener and the ghost", () => {
    const { field, ctl } = setup()
    ctl.set("On it!", "m1")
    ctl.detach()
    expect(field.hasAttribute("data-suggestion")).toBe(false)
    expect((field.listeners.keydown || []).length).toBe(0)
    expect((field.listeners.paste || []).length).toBe(0)
    expect((field.listeners.input || []).length).toBe(0)
  })
})

describe("SuggestionController (touch)", () => {
  it("shows a chip instead of ghost text, and a tap fills the field", () => {
    const { field, host, hydrate, ctl } = setup({ coarse: true })
    ctl.set("On it!", "m1")

    expect(field.hasAttribute("data-suggestion")).toBe(false)
    expect(host.children.length).toBe(1)
    const chip = host.children[0]
    expect(chip.getAttribute("data-role")).toBe("compose-suggestion-chip")
    expect(chip.textContent).toBe("On it!")

    // Keys never act on touch: there is no ghost text to accept.
    press(field, key("Enter"))
    expect(hydrate).not.toHaveBeenCalled()

    chip.click()
    expect(field.text).toBe("On it!")
    expect(host.children.length).toBe(0)
  })

  it("the chip goes away when the person types", () => {
    const { field, host, ctl } = setup({ coarse: true })
    ctl.set("On it!", "m1")
    field.text = "h"
    field.dispatchEvent({ type: "input" })
    expect(host.children.length).toBe(0)
  })
})

// Task 01a2bd72: the server now sends up to 280 characters of whole
// sentences. The client must insert exactly that text, never a shortened
// copy of what the chip or the ghost happens to paint.
function longSuggestion() {
  const sentence = "Sounds good, I will pull the numbers together and send them over. "
  let s = ""
  while (s.length < 280) s += sentence
  s = s.slice(0, 279).trimEnd()
  s = s.padEnd(279, "x") + "."
  return s
}

describe("long suggestions are inserted whole", () => {
  const LONG = longSuggestion()

  it("the fixture is 280 characters and has no ellipsis of its own", () => {
    expect(LONG.length).toBe(280)
    expect(LONG.includes("…")).toBe(false)
  })

  it("(a) coarse: a chip tap hydrates the full 280 characters, even if the chip's text were shortened", () => {
    const { field, host, hydrate, ctl } = setup({ coarse: true })
    ctl.set(LONG, "m1")
    const chip = host.children[0]
    expect(chip.textContent).toBe(LONG)

    // What the chip paints is not what gets inserted.
    chip.textContent = LONG.slice(0, 40) + "…"
    chip.click()

    expect(hydrate).toHaveBeenCalledTimes(1)
    expect(hydrate.mock.calls[0][1]).toBe(LONG)
    expect(field.text).toBe(LONG)
    expect(field.text.length).toBe(280)
  })

  it("(b) fine: Tab inserts the full 280 characters", () => {
    const { field, hydrate, ctl } = setup()
    ctl.set(LONG, "m1")
    expect(field.getAttribute("data-suggestion")).toBe(LONG)

    const e = press(field, key("Tab"))
    expect(e.defaultPrevented).toBe(true)
    expect(hydrate).toHaveBeenCalledTimes(1)
    expect(hydrate.mock.calls[0][1]).toBe(LONG)
    expect(field.text).toBe(LONG)
  })

  it("(c) neither path ends the text in a '…' the suggestion did not contain", () => {
    const fine = setup()
    fine.ctl.set(LONG, "m1")
    press(fine.field, key("Tab"))

    const coarse = setup({ coarse: true })
    coarse.ctl.set(LONG, "m1")
    coarse.host.children[0].click()

    for (const { field, hydrate } of [fine, coarse]) {
      for (const [, text] of hydrate.mock.calls) {
        expect(text.endsWith("…")).toBe(false)
        expect(text).toBe(LONG)
      }
      expect(field.text.endsWith("…")).toBe(false)
    }
  })

  for (const coarse of [false, true]) {
    const label = coarse ? "coarse" : "fine"

    it(`(d) ${label}: a paste while the suggestion shows dismisses it at the paste and keeps only the pasted text`, () => {
      const { field, host, hydrate, ctl } = setup({ coarse })
      ctl.set(LONG, "m1")

      // The browser fires `paste` before it inserts anything; the
      // suggestion must already be gone at that point.
      field.dispatchEvent({ type: "paste" })
      expect(field.hasAttribute("data-suggestion")).toBe(false)
      expect(host.children.length).toBe(0)

      field.text = "pasted words"
      field.dispatchEvent({ type: "input" })

      expect(hydrate).not.toHaveBeenCalled()
      expect(field.text).toBe("pasted words")
      expect(field.hasAttribute("data-suggestion")).toBe(false)
      expect(host.children.length).toBe(0)
    })

    it(`(e) ${label}: a suggestion arriving while the field holds text leaves the text unchanged`, () => {
      const { field, host, hydrate, ctl } = setup({ coarse })
      field.text = "already typed"

      ctl.set(LONG, "m2")

      expect(hydrate).not.toHaveBeenCalled()
      expect(field.text).toBe("already typed")
      expect(field.dispatched).not.toContain("input")
      // No chip on touch. (On a fine pointer `data-suggestion` may be set,
      // but CSS paints it only on `:empty`, so nothing shows.)
      expect(host.children.length).toBe(0)

      // Tab does nothing to the field either.
      const e = press(field, key("Tab"))
      expect(e.defaultPrevented).toBe(false)
      expect(field.text).toBe("already typed")
    })
  }
})

describe("the island", () => {
  it("exports the controller and publishes it on window for the loader", () => {
    expect(island.SuggestionController).toBe(SuggestionController)
    expect(island.ENTER_SENDS_SUGGESTION).toBe(false)
  })
})
