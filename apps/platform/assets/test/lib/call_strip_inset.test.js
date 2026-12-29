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

describe("app.css keeps the strip above the phone's sheets", () => {
  // Read lazily so the fs import stays local to this guard.
  const css = () => require("node:fs").readFileSync(require("node:path").resolve(__dirname, "../../css/app.css"), "utf8")
  const block = () => {
    const src = css()
    const start = src.indexOf("@media (width < 64rem) {\n  #meeting-top-bar")
    expect(start).toBeGreaterThan(-1)
    return src.slice(start, src.indexOf("\n}\n", start))
  }

  it("raises the strip over the generic sheet (z 100) and the calendar's scrims", () => {
    expect(block()).toMatch(/#meeting-top-bar \{\s*z-index: 101;\s*\}/)
  })

  it("caps a bottom sheet and the calendar details below the strip", () => {
    const b = block()
    // Zero-specificity scope: a sheet with its own height rule keeps it.
    expect(b).toContain(":where(:root:has(#meeting-top-bar) .sheet) .sheet-panel")
    expect(b).toContain(":root:has(#meeting-top-bar) .cal-details")
    expect(b.match(/calc\(100dvh - var\(--call-strip-bottom, 0px\)\)/g).length).toBe(2)
  })

  // Moore's review after the canvas merge: the phone Live Canvas panel
  // (`fixed inset-0 z-50`) sat under the strip (z 101), which covered its top
  // bar and the content below it. Measured at 390x844 with a 59px notch:
  // panel Close, version-history Close, viewer Back and the file drawer's
  // Close all hit the strip before this rule, their own control after it.
  const rule = (b, sel) => {
    const at = b.indexOf(sel)
    expect(at, `${sel} is in the block`).toBeGreaterThan(-1)
    return b.slice(at, b.indexOf("}", at) + 1)
  }

  it("starts the phone canvas panel, the viewer and the file drawer below the strip", () => {
    const r = rule(block(), ":root:has(#meeting-top-bar) #canvas-mobile-overlay,")
    expect(r).toContain(":root:has(#meeting-top-bar) #chat-viewer,")
    expect(r).toContain(':root:has(#meeting-top-bar) [data-role="files-detail-mobile"]')
    expect(r).toMatch(/\{\s*top: var\(--call-strip-bottom, 0px\);\s*\}$/)
  })

  it("drops the close bar's second safe-area inset under the strip", () => {
    const r = rule(block(), ":root:has(#meeting-top-bar) #canvas-mobile-overlay > .overlay-close-bar,")
    expect(r).toContain(":root:has(#meeting-top-bar) #chat-viewer > .overlay-close-bar")
    expect(r).toMatch(/\{\s*height: 3\.5rem;\s*padding-top: 0;\s*\}$/)
  })

  it("moves the panel's version history down with it", () => {
    const r = rule(block(), ':root:has(#meeting-top-bar) [id^="canvas-versions-panel-mobile-"]')
    expect(r).toMatch(/\{\s*top: calc\(var\(--call-strip-bottom, 0px\) \+ 3\.5rem\);\s*\}$/)
  })
})

// Stage 4 re-review: a top toast (the refusal flash, the reconnect toasts,
// the nav-rollback toast) covered the strip's controls on desktop and sat
// under the strip on the phone. While the strip is mounted, every top toast
// starts 1rem below its bottom edge, at every width (not inside the
// `width < 64rem` block).
describe("app.css stacks notices below the strip", () => {
  const css = () => require("node:fs").readFileSync(require("node:path").resolve(__dirname, "../../css/app.css"), "utf8")
  const RULE = /:root:has\(#meeting-top-bar\) \.toast\.toast-top \{\s*top: calc\(var\(--call-strip-bottom, 0px\) \+ 1rem\);\s*\}/

  it("offsets every top toast by the strip's bottom edge", () => {
    expect(css()).toMatch(RULE)
  })

  it("is unlayered and outside any media query", () => {
    const src = css()
    const at = src.search(RULE)
    // Walk the braces before the rule: depth 0 means top level.
    let depth = 0
    for (let i = 0; i < at; i++) {
      if (src[i] === "{") depth++
      else if (src[i] === "}") depth--
    }
    expect(depth).toBe(0)
  })

  it("the flash and the nav-rollback toast are top toasts the rule reaches", () => {
    const fs = require("node:fs")
    const path = require("node:path")
    const core = fs.readFileSync(path.resolve(__dirname, "../../../lib/platform_web/components/core_components.ex"), "utf8")
    const nav = fs.readFileSync(path.resolve(__dirname, "../../js/lib/nav_pending.js"), "utf8")
    expect(core).toMatch(/class="toast toast-top /)
    expect(nav).toMatch(/"toast toast-top /)
  })
})
