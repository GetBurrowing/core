import { describe, it, expect, vi } from "vitest"
import { trackStripInset, VAR } from "../../js/lib/call_strip_inset.js"

// Task 01a2ba9f stage 4: the phone's sheets learn where the in-call strip
// ends, so app.css can keep them below it.

function setup({ strip = true, bottom = 187.4 } = {}) {
  const props = {}
  const root = {
    style: {
      setProperty: (k, v) => (props[k] = v),
      removeProperty: (k) => delete props[k],
    },
  }
  const el = { getBoundingClientRect: () => ({ bottom }) }
  const doc = { documentElement: root, getElementById: (id) => (strip && id === "meeting-top-bar" ? el : null) }
  const observed = []
  let roCallback = null
  class RO {
    constructor(cb) {
      roCallback = cb
    }
    observe(t) {
      observed.push(t)
    }
    disconnect() {
      observed.length = 0
    }
  }
  const win = new EventTarget()
  win.ResizeObserver = RO
  return { win, doc, props, el, observed, resize: () => roCallback(), setBottom: (b) => (el.getBoundingClientRect = () => ({ bottom: b })) }
}

describe("call strip inset", () => {
  it("publishes the strip's bottom edge and follows its size and the viewport", () => {
    const s = setup()
    const stop = trackStripInset(s.win, s.doc)
    expect(s.props[VAR]).toBe("187px")
    expect(s.observed).toEqual([s.el])

    s.setBottom(120)
    s.resize()
    expect(s.props[VAR]).toBe("120px")

    s.setBottom(150)
    s.win.dispatchEvent(new Event("resize"))
    expect(s.props[VAR]).toBe("150px")

    stop()
    expect(s.props[VAR]).toBeUndefined()
    expect(s.observed).toEqual([])
    s.setBottom(99)
    s.win.dispatchEvent(new Event("resize"))
    expect(s.props[VAR]).toBeUndefined()
  })

  it("no strip: nothing set, and stop is safe", () => {
    const s = setup({ strip: false })
    const stop = trackStripInset(s.win, s.doc)
    expect(s.props).toEqual({})
    expect(() => stop()).not.toThrow()
  })
})
