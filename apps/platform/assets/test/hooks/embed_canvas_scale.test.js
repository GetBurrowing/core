import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import EmbedCanvasScale from "../../js/hooks/embed_canvas_scale.js"
import * as expandIsland from "../../js/embed_expand_island.js"
import {
  openLayerCount,
  __resetForTests as resetLayers,
  CLOSE_BAR_CLASS,
  CLOSE_CONTROL_CLASS,
} from "../../js/lib/dismissable_overlay.js"

/**
 * Tests for the `EmbedCanvasScale` hook's `updated()` live-update path.
 *
 * Bug fixed: after PR #424 made canvas panes live-refresh on the
 * `:canvas_patched` PubSub, patching an `embed`-kind canvas's `srcdoc`
 * stopped propagating to the iframe. The wrapper carries
 * `phx-update="ignore"` so morphdom doesn't recurse into the iframe child;
 * the wrapper's `data-srcdoc` attribute updates fine but the iframe stays
 * frozen on the old content. The hook's `updated()` must copy the new
 * `dataset.srcdoc` onto the iframe's `srcdoc` PROPERTY (forcing the
 * browser to reload it), and gate duplicate writes so non-srcdoc patches
 * don't needlessly reload the iframe.
 *
 * The hook runs in vitest's default `node` env (no jsdom), so we build a
 * minimal fake wrapper + iframe. Recording every srcdoc write lets us
 * assert (a) the new srcdoc IS written on a real change, and (b) the
 * iframe is NOT rewritten when only non-srcdoc dataset values change.
 */

// ── Fakes ──────────────────────────────────────────────────────────────

function fakeIframe(initialSrcdoc = "") {
  const iframe = {
    style: {},
    _srcdocWrites: [],
    get srcdoc() {
      return this._srcdoc
    },
    set srcdoc(v) {
      this._srcdoc = v
      this._srcdocWrites.push(v)
    },
  }
  iframe._srcdoc = initialSrcdoc
  return iframe
}

function fakeWrapper({ srcdoc = "", width = 600, height = 400, minScale } = {}) {
  const wrapper = {
    dataset: {
      srcdoc,
      declaredWidth: String(width),
      declaredHeight: String(height),
    },
    style: {},
    clientWidth: 800,
    _iframe: null,
    _expandBtn: null,
    querySelector(sel) {
      if (sel === "iframe") return this._iframe
      if (sel === "[data-embed-expand]") return this._expandBtn
      return null
    },
  }
  if (minScale !== undefined) wrapper.dataset.minScale = String(minScale)
  return wrapper
}

// The expanded view is the `embed_expand` island, loaded on the first tap; the
// `_loadIsland` seam hands the hook the real island module without a script tag.
function buildHook(el, loadIsland = () => Promise.resolve(expandIsland)) {
  const hook = Object.create(EmbedCanvasScale)
  hook.el = el
  hook._loadIsland = loadIsland
  return hook
}

// ── Tests ──────────────────────────────────────────────────────────────

describe("EmbedCanvasScale — updated() propagates srcdoc to iframe", () => {
  let priorRO
  let priorWindow

  beforeEach(() => {
    // Hook prefers ResizeObserver; provide a no-op so the resize branch
    // doesn't try to add a window listener that pulls in globalThis.window.
    priorRO = globalThis.ResizeObserver
    globalThis.ResizeObserver = class {
      observe() {}
      disconnect() {}
    }
    priorWindow = globalThis.window
    globalThis.window = priorWindow || {}
  })

  afterEach(() => {
    globalThis.ResizeObserver = priorRO
    globalThis.window = priorWindow
  })

  it("writes the new srcdoc to iframe.srcdoc on dataset change", async () => {
    const srcA = "<!doctype html><html><body style=background:red>v1</body></html>"
    const srcB = "<!doctype html><html><body style=background:blue>v2</body></html>"

    const wrapper = fakeWrapper({ srcdoc: srcA })
    const iframe = fakeIframe(srcA)
    wrapper._iframe = iframe

    const hook = buildHook(wrapper)
    hook.mounted()

    // After mount, the hook has only queried srcdoc — no writes yet.
    expect(iframe._srcdocWrites).toEqual([])

    // The server re-renders with new srcdoc — morphdom patches dataset
    // but leaves the iframe alone (phx-update=ignore wrapper).
    wrapper.dataset.srcdoc = srcB
    hook.updated()

    expect(iframe._srcdocWrites).toEqual([srcB])
    expect(iframe.srcdoc).toBe(srcB)
  })

  it("does NOT rewrite iframe.srcdoc when dataset.srcdoc is unchanged", async () => {
    const src = "<!doctype html><html><body>same</body></html>"
    const wrapper = fakeWrapper({ srcdoc: src })
    const iframe = fakeIframe(src)
    wrapper._iframe = iframe

    const hook = buildHook(wrapper)
    hook.mounted()

    // A patch arrives that changes width but NOT srcdoc (e.g. someone
    // resized the embed node's declared dims). The iframe must not be
    // reloaded — that would flash a blank frame for no reason.
    wrapper.dataset.declaredWidth = "900"
    hook.updated()

    expect(iframe._srcdocWrites).toEqual([])
  })

  it("refreshes cached dims so a subsequent applyScale sees the new size", async () => {
    const wrapper = fakeWrapper({ srcdoc: "x", width: 600, height: 400 })
    const iframe = fakeIframe("x")
    wrapper._iframe = iframe
    wrapper.clientWidth = 600

    const hook = buildHook(wrapper)
    hook.mounted()
    expect(hook.declaredWidth).toBe(600)

    // Embed-node props patched: declared width grew to 1200.
    wrapper.dataset.declaredWidth = "1200"
    wrapper.dataset.declaredHeight = "800"
    hook.updated()

    expect(hook.declaredWidth).toBe(1200)
    expect(hook.declaredHeight).toBe(800)
    // applyScale ran with the new dims — scale = clientWidth(600)/1200 = 0.5
    expect(iframe.style.width).toBe("1200px")
    expect(iframe.style.transform).toBe("scale(0.5)")
  })

  it("no-ops cleanly when the iframe is missing", async () => {
    const wrapper = fakeWrapper({ srcdoc: "x" })
    wrapper._iframe = null

    const hook = buildHook(wrapper)
    // Hook's mounted() returns early when iframe is null and never sets
    // up cached state. Calling updated() in that pathological case must
    // not throw.
    hook.mounted()

    wrapper.dataset.srcdoc = "y"
    expect(() => hook.updated()).not.toThrow()
  })

  it("survives back-to-back srcdoc patches without dropping writes", async () => {
    const wrapper = fakeWrapper({ srcdoc: "A" })
    const iframe = fakeIframe("A")
    wrapper._iframe = iframe

    const hook = buildHook(wrapper)
    hook.mounted()

    wrapper.dataset.srcdoc = "B"
    hook.updated()
    wrapper.dataset.srcdoc = "C"
    hook.updated()
    // A second updated with no change must not produce another write.
    hook.updated()

    expect(iframe._srcdocWrites).toEqual(["B", "C"])
  })
})

// ── Scripted mode (task 01a1316b-677a) ─────────────────────────────────
//
// A `scripts: true` embed's wrapper carries `data-scripted-src` and NO
// `data-srcdoc`. The hook must never touch `srcdoc` in that mode: srcdoc
// wins over src, so script-bearing HTML written there would run under the
// Suite page's CSP instead of the sealed /proto one.

// A window with listener bookkeeping and a history whose back() only records
// the call; a test fires the echoing popstate itself, as a browser does
// asynchronously after back().
function fakeWindow() {
  const listeners = {}
  const w = {
    location: { href: "https://app.test/canvases/c1" },
    history: {
      state: null,
      pushState: vi.fn((state) => {
        w.history.state = state
      }),
      back: vi.fn(),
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

function fakeScriptedIframe(src) {
  const iframe = fakeIframe(undefined)
  iframe._src = src
  iframe._srcWrites = []
  Object.defineProperty(iframe, "src", {
    get() {
      return this._src
    },
    set(v) {
      this._src = v
      this._srcWrites.push(v)
    },
  })
  return iframe
}

function fakeScriptedWrapper(src) {
  const wrapper = fakeWrapper()
  delete wrapper.dataset.srcdoc
  wrapper.dataset.scriptedSrc = src
  return wrapper
}

function fakeElement(tag) {
  const el = {
    tagName: tag.toUpperCase(),
    style: {},
    attributes: {},
    children: [],
    _srcdocWrites: [],
    setAttribute(k, v) {
      this.attributes[k] = v
    },
    getAttribute(k) {
      return this.attributes[k]
    },
    appendChild(c) {
      this.children.push(c)
    },
    addEventListener() {},
    remove() {},
  }
  Object.defineProperty(el, "srcdoc", {
    get() {
      return this._srcdoc
    },
    set(v) {
      this._srcdoc = v
      this._srcdocWrites.push(v)
    },
  })
  return el
}

describe("EmbedCanvasScale — scripted mode", () => {
  let priorRO
  let priorWindow
  let priorDocument
  let created

  beforeEach(() => {
    priorRO = globalThis.ResizeObserver
    globalThis.ResizeObserver = class {
      observe() {}
      disconnect() {}
    }
    priorWindow = globalThis.window
    globalThis.window = fakeWindow()
    resetLayers()
    priorDocument = globalThis.document
    created = []
    globalThis.document = {
      createElement(tag) {
        const el = fakeElement(tag)
        created.push(el)
        return el
      },
      addEventListener() {},
      removeEventListener() {},
      body: { appendChild() {} },
    }
  })

  afterEach(() => {
    resetLayers()
    globalThis.ResizeObserver = priorRO
    globalThis.window = priorWindow
    globalThis.document = priorDocument
  })

  it("updated() moves iframe.src to a new version and never writes srcdoc", async () => {
    const wrapper = fakeScriptedWrapper("/proto/p/1/")
    const iframe = fakeScriptedIframe("/proto/p/1/")
    wrapper._iframe = iframe

    const hook = buildHook(wrapper)
    hook.mounted()
    expect(iframe._srcWrites).toEqual([])

    // An unrelated re-render (dims only) reloads nothing.
    wrapper.dataset.declaredWidth = "900"
    hook.updated()
    expect(iframe._srcWrites).toEqual([])

    // The embed's HTML changed: the server stamped version 2.
    wrapper.dataset.scriptedSrc = "/proto/p/2/"
    hook.updated()
    hook.updated()

    expect(iframe._srcWrites).toEqual(["/proto/p/2/"])
    expect(iframe._srcdocWrites).toEqual([])
  })

  it("ignores a data-srcdoc that appears on a scripted wrapper", async () => {
    const wrapper = fakeScriptedWrapper("/proto/p/1/")
    const iframe = fakeScriptedIframe("/proto/p/1/")
    wrapper._iframe = iframe

    const hook = buildHook(wrapper)
    hook.mounted()

    // Belt and braces: even if a srcdoc reached this wrapper's dataset, the
    // allow-scripts frame must never receive it.
    wrapper.dataset.srcdoc = "<script>fetch('/api/me')</script>"
    hook.updated()

    expect(iframe._srcdocWrites).toEqual([])
    expect(iframe._srcWrites).toEqual([])
  })

  it("the expand overlay frames the same src with sandbox allow-scripts", async () => {
    const wrapper = fakeScriptedWrapper("/proto/p/3/")
    wrapper._iframe = fakeScriptedIframe("/proto/p/3/")

    const hook = buildHook(wrapper)
    hook.mounted()
    await hook.openExpand()

    const frames = created.filter((el) => el.tagName === "IFRAME")
    expect(frames.length).toBe(1)
    const [frame] = frames
    expect(frame.getAttribute("sandbox")).toBe("allow-scripts")
    expect(frame.getAttribute("referrerpolicy")).toBe("no-referrer")
    expect(frame.src).toBe("/proto/p/3/")
    expect(frame._srcdocWrites).toEqual([])

    hook.closeExpand()
  })

  it("the srcdoc expand overlay is unchanged: sandbox empty, srcdoc set", async () => {
    const wrapper = fakeWrapper({ srcdoc: "<p>static</p>" })
    wrapper._iframe = fakeIframe("<p>static</p>")

    const hook = buildHook(wrapper)
    hook.mounted()
    await hook.openExpand()

    const [frame] = created.filter((el) => el.tagName === "IFRAME")
    expect(frame.getAttribute("sandbox")).toBe("")
    expect(frame.srcdoc).toContain("<p>static</p>")
    expect(frame.src).toBe(undefined)

    hook.closeExpand()
  })
})

// ── Expand overlay is a dismissable_overlay layer (task 01a2ba1f stage 1) ──
//
// On a phone the expand overlay covered the canvas's own close and the bottom
// nav, put its Close in the status-bar band, and pushed no history entry, so
// back left the canvas (standalone) or closed the panel too (chat). It must
// join the overlay stack: one entry on open, back closes it and only it, its
// Close is a 44x44 control in the safe-area close bar, and a navigation that
// destroys the hook releases the layer without history.back().

function overlayElement(tag) {
  const el = {
    tagName: tag.toUpperCase(),
    style: {},
    attributes: {},
    children: [],
    listeners: {},
    removed: false,
    focused: 0,
    textContent: "",
    setAttribute(k, v) {
      this.attributes[k] = String(v)
    },
    getAttribute(k) {
      return k in this.attributes ? this.attributes[k] : null
    },
    appendChild(c) {
      c.parentNode = this
      this.children.push(c)
    },
    addEventListener(type, fn) {
      ;(this.listeners[type] ||= []).push(fn)
    },
    click(target = el) {
      for (const fn of this.listeners.click || []) fn({ target, preventDefault() {} })
    },
    focus() {
      this.focused += 1
    },
    remove() {
      this.removed = true
    },
  }
  return el
}

describe("EmbedCanvasScale — expand overlay joins the overlay stack", () => {
  let priorRO, priorWindow, priorDocument, win, created, appended

  beforeEach(() => {
    priorRO = globalThis.ResizeObserver
    globalThis.ResizeObserver = class {
      observe() {}
      disconnect() {}
    }
    priorWindow = globalThis.window
    win = fakeWindow()
    globalThis.window = win
    resetLayers()
    priorDocument = globalThis.document
    created = []
    appended = []
    globalThis.document = {
      createElement(tag) {
        const el = overlayElement(tag)
        created.push(el)
        return el
      },
      addEventListener() {},
      removeEventListener() {},
      body: {
        appendChild(el) {
          appended.push(el)
        },
      },
    }
  })

  afterEach(() => {
    resetLayers()
    globalThis.ResizeObserver = priorRO
    globalThis.window = priorWindow
    globalThis.document = priorDocument
  })

  async function openHook() {
    const wrapper = fakeWrapper({ srcdoc: "<p>tall</p>", width: 390, height: 2000 })
    wrapper._iframe = fakeIframe("<p>tall</p>")
    const hook = buildHook(wrapper)
    hook.mounted()
    await hook.openExpand()
    const overlay = appended[0]
    const button = created.find((el) => el.tagName === "BUTTON")
    const bar = created.find((el) => el.getAttribute("data-embed-expand-bar") !== null)
    const scroller = overlay.children[1]
    return { hook, overlay, button, bar, scroller }
  }

  const classes = (el) => (el.getAttribute("class") || "").split(/\s+/)

  it("opening pushes exactly one history entry", async () => {
    const { overlay } = await openHook()
    expect(overlay.getAttribute("data-embed-expand-overlay")).toBe("")
    expect(openLayerCount()).toBe(1)
    expect(win.history.pushState).toHaveBeenCalledTimes(1)
  })

  it("browser back (popstate) closes the overlay and nothing more", async () => {
    const { hook, overlay } = await openHook()
    win.fire("popstate")
    expect(overlay.removed).toBe(true)
    expect(hook.overlay).toBe(null)
    expect(openLayerCount()).toBe(0)
    // The entry was already popped by the browser: no second back().
    expect(win.history.back).not.toHaveBeenCalled()
  })

  it("Close is a 44x44 overlay-close-control inside the safe-area overlay-close-bar", async () => {
    const { button, bar } = await openHook()
    expect(classes(button)).toContain(CLOSE_CONTROL_CLASS)
    expect(classes(bar)).toContain(CLOSE_BAR_CLASS)
    expect(button.parentNode).toBe(bar)
    expect(button.getAttribute("aria-label")).toBe("Close expanded canvas")
    expect(button.textContent).toBe("Close")
    // Focus moves to Close on open.
    expect(button.focused).toBe(1)
  })

  it("colour comes from semantic classes, never inline white/black/rgba", async () => {
    const { overlay, button, bar, scroller } = await openHook()
    for (const el of [overlay, button, bar, scroller]) {
      expect(el.style.background).toBe(undefined)
      expect(el.style.color).toBe(undefined)
    }
    expect(classes(bar)).toEqual(expect.arrayContaining(["bg-base-100", "text-base-content"]))
    expect(classes(button)).toEqual(expect.arrayContaining(["bg-base-100", "text-base-content", "focus-visible-ring"]))
    expect(classes(overlay)).toContain("bg-base-content/80")
  })

  it("Close tap closes one layer through the handle, consuming its entry once", async () => {
    const { button, overlay } = await openHook()
    button.click()
    expect(overlay.removed).toBe(true)
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).toHaveBeenCalledTimes(1)
  })

  it("a backdrop tap closes it the same way; a tap on the frame does not", async () => {
    const { scroller, overlay } = await openHook()
    scroller.click(scroller.children[0])
    expect(overlay.removed).toBe(false)
    scroller.click(scroller)
    expect(overlay.removed).toBe(true)
    expect(win.history.back).toHaveBeenCalledTimes(1)
  })

  it("Escape closes the overlay as the top layer", async () => {
    const { overlay } = await openHook()
    win.fire("keydown", { key: "Escape", preventDefault() {}, stopImmediatePropagation() {} })
    expect(overlay.removed).toBe(true)
    expect(win.history.back).toHaveBeenCalledTimes(1)
  })

  const setWidth = (phone) => {
    win.matchMedia = vi.fn((q) => ({ matches: q === "(max-width: 1023.98px)" ? phone : false }))
  }

  it("the expanded frame fills the space below the bar, not the declared size", async () => {
    // A 390x2000 embed (or a 960x320 one squeezed to a phone) clipped its
    // reflowed content when the frame kept the declared height.
    setWidth(true)
    const { scroller } = await openHook()
    const frame = scroller.children[0]
    expect(frame.tagName).toBe("IFRAME")
    expect(frame.style.width).toBe("100%")
    expect(frame.style.height).toBe("100%")
    expect(frame.style.maxWidth).toBe(undefined)
  })

  it("from lg up the expanded frame keeps the embed's declared size, as on main (stage 1 follow-up per Moore)", async () => {
    setWidth(false)
    const { scroller } = await openHook()
    const frame = scroller.children[0]
    expect(frame.style.width).toBe("390px")
    expect(frame.style.height).toBe("2000px")
    expect(frame.style.maxWidth).toBe("100%")
  })

  it("a scripted embed keeps its declared size at every width, as on main", async () => {
    for (const phone of [true, false]) {
      resetLayers()
      appended.length = 0
      created.length = 0
      setWidth(phone)
      const wrapper = fakeScriptedWrapper("/proto/p/1/")
      wrapper.dataset.declaredWidth = "390"
      wrapper.dataset.declaredHeight = "2000"
      wrapper._iframe = fakeScriptedIframe("/proto/p/1/")
      const hook = buildHook(wrapper)
      hook.mounted()
      await hook.openExpand()
      const frame = appended[0].children[1].children[0]
      expect(frame.style.width).toBe("390px")
      expect(frame.style.height).toBe("2000px")
      expect(frame.style.maxWidth).toBe("100%")
    }
  })

  it("destroyed() with the overlay open releases the layer without history.back()", async () => {
    const { hook, overlay } = await openHook()
    hook.destroyed()
    expect(overlay.removed).toBe(true)
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).not.toHaveBeenCalled()
  })
})

// ── The expanded view loads as an island on the first tap (task 01a2ba1f) ──
//
// app.js sits at its byte ceiling, so the code that builds the expanded view
// is the `embed_expand` island, fetched through lib/load_island.js on the
// first tap. A tap while it loads must not open a second view, a hook
// destroyed while it loads must open none, and a failed load must leave the
// next tap to try again.

function deferred() {
  let resolve, reject
  const promise = new Promise((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

describe("EmbedCanvasScale — the expanded view is an island loaded on the first tap", () => {
  let priorRO, priorWindow, priorDocument, win, appended, scripts

  beforeEach(() => {
    priorRO = globalThis.ResizeObserver
    globalThis.ResizeObserver = class {
      observe() {}
      disconnect() {}
    }
    priorWindow = globalThis.window
    win = fakeWindow()
    globalThis.window = win
    resetLayers()
    priorDocument = globalThis.document
    appended = []
    scripts = []
    globalThis.document = {
      createElement: (tag) => overlayElement(tag),
      addEventListener() {},
      removeEventListener() {},
      head: { appendChild: (el) => scripts.push(el) },
      body: { appendChild: (el) => appended.push(el) },
    }
  })

  afterEach(() => {
    resetLayers()
    globalThis.ResizeObserver = priorRO
    globalThis.window = priorWindow
    globalThis.document = priorDocument
  })

  function mountHook(loadIsland) {
    const wrapper = fakeWrapper({ srcdoc: "<p>tall</p>", width: 390, height: 2000 })
    wrapper._iframe = fakeIframe("<p>tall</p>")
    const hook = buildHook(wrapper, loadIsland)
    hook.mounted()
    return hook
  }

  it("(a) a second tap while the island loads opens only one view", async () => {
    const load = deferred()
    const loader = vi.fn(() => load.promise)
    const hook = mountHook(loader)

    const first = hook.openExpand()
    const second = hook.openExpand()
    expect(appended).toEqual([])

    load.resolve(expandIsland)
    await Promise.all([first, second])

    expect(appended.length).toBe(1)
    expect(openLayerCount()).toBe(1)
    expect(win.history.pushState).toHaveBeenCalledTimes(1)
    expect(loader).toHaveBeenCalledTimes(1)

    // A tap with the view open opens nothing more, and back closes it.
    await hook.openExpand()
    expect(appended.length).toBe(1)
    win.fire("popstate")
    expect(appended[0].removed).toBe(true)
    expect(openLayerCount()).toBe(0)
  })

  it("(b) leaving the page while the island loads opens no view", async () => {
    const load = deferred()
    const hook = mountHook(() => load.promise)

    const pending = hook.openExpand()
    hook.destroyed()
    load.resolve(expandIsland)
    await pending

    expect(appended).toEqual([])
    expect(hook.overlay).toBeFalsy()
    expect(openLayerCount()).toBe(0)
    expect(win.history.pushState).not.toHaveBeenCalled()
    expect(win.history.back).not.toHaveBeenCalled()
  })

  it("(c) after a failed load, tapping again retries and opens the view", async () => {
    const loader = vi
      .fn()
      .mockImplementationOnce(() => Promise.reject(new Error("offline")))
      .mockImplementation(() => Promise.resolve(expandIsland))
    const hook = mountHook(loader)

    await hook.openExpand()
    expect(appended).toEqual([])
    expect(openLayerCount()).toBe(0)

    await hook.openExpand()
    expect(loader).toHaveBeenCalledTimes(2)
    expect(appended.length).toBe(1)
    expect(openLayerCount()).toBe(1)
    expect(appended[0].getAttribute("data-embed-expand-overlay")).toBe("")
  })

  it("without the seam it fetches /assets/js/embed_expand_island.js once, and a failed script is fetched again", async () => {
    const hook = mountHook(undefined)
    delete hook._loadIsland

    const first = hook.openExpand()
    hook.openExpand()
    expect(scripts.map((s) => s.src)).toEqual(["/assets/js/embed_expand_island.js"])
    scripts[0].onerror(new Error("offline"))
    await first
    expect(appended).toEqual([])

    const retry = hook.openExpand()
    expect(scripts.length).toBe(2)
    win.__burrow_embed_expand = expandIsland
    scripts[1].onload()
    await retry
    expect(appended.length).toBe(1)
    expect(openLayerCount()).toBe(1)
  })

  it("the island is handed openLayer: its layer is on app.js's one overlay stack", async () => {
    const seen = []
    const island = {
      openExpandView: (hook, openLayer, barClass, controlClass) => {
        seen.push({ openLayer, barClass, controlClass })
        return expandIsland.openExpandView(hook, openLayer, barClass, controlClass)
      },
    }
    const hook = mountHook(() => Promise.resolve(island))
    await hook.openExpand()
    expect(seen.length).toBe(1)
    expect(seen[0].barClass).toBe(CLOSE_BAR_CLASS)
    expect(seen[0].controlClass).toBe(CLOSE_CONTROL_CLASS)
    // The stack this test file reads is the one the view joined.
    expect(openLayerCount()).toBe(1)
    hook.closeExpand()
    expect(openLayerCount()).toBe(0)
    expect(win.history.back).toHaveBeenCalledTimes(1)
  })
})

// ── Touch pass-through over inline srcdoc embeds (CSS guard) ──────────────
//
// On a coarse pointer the inline, non-scripted embed iframe takes no pointer
// events, so a swipe begun over a tall embed scrolls the page or panel. Only
// that selector: scripted embeds and the prototype kind keep their gestures.

const here = path.dirname(fileURLToPath(import.meta.url))
const CSS = fs.readFileSync(path.resolve(here, "../../css/app.css"), "utf8").replace(/\/\*[\s\S]*?\*\//g, "")

/** Bodies of every `@media (pointer: coarse)` block (exact prelude). */
function coarseBlocks() {
  const out = []
  const re = /@media\s*\(pointer:\s*coarse\)\s*\{/g
  let m
  while ((m = re.exec(CSS))) {
    let depth = 1
    let i = re.lastIndex
    while (depth > 0 && i < CSS.length) {
      if (CSS[i] === "{") depth++
      else if (CSS[i] === "}") depth--
      i++
    }
    out.push(CSS.slice(re.lastIndex, i - 1))
  }
  return out
}

/** [{selector, body}] rules directly inside a block body. */
function rules(block) {
  const out = []
  const re = /([^{}]+)\{([^{}]*)\}/g
  let m
  while ((m = re.exec(block))) out.push({ selector: m[1].trim(), body: m[2] })
  return out
}

describe("EmbedCanvasScale — coarse-pointer touch pass-through (app.css)", () => {
  const SRCDOC_IFRAME = '[phx-hook="EmbedCanvasScale"][data-srcdoc] > iframe'

  it("the inline srcdoc embed iframe takes no pointer events on a coarse pointer", async () => {
    const hits = coarseBlocks()
      .flatMap(rules)
      .filter((r) => /pointer-events:\s*none/.test(r.body))
    expect(hits.map((r) => r.selector)).toContain(SRCDOC_IFRAME)
  })

  it("no other iframe selector loses pointer events anywhere in app.css", async () => {
    const re = /([^{}]+)\{([^{}]*pointer-events:\s*none[^{}]*)\}/g
    const iframeSelectors = []
    let m
    while ((m = re.exec(CSS))) {
      for (const sel of m[1].split(",").map((x) => x.trim())) {
        if (/iframe/.test(sel)) iframeSelectors.push(sel)
      }
    }
    expect(iframeSelectors).toEqual([SRCDOC_IFRAME])
  })

  it("the expand control is fully opaque with a 44x44 target on a coarse pointer", async () => {
    const expand = coarseBlocks()
      .flatMap(rules)
      .find((r) => r.selector === "[data-embed-expand]")
    expect(expand).toBeTruthy()
    expect(expand.body).toMatch(/opacity:\s*1\b/)
    expect(expand.body).toMatch(/min-width:\s*2\.75rem/)
    expect(expand.body).toMatch(/min-height:\s*2\.75rem/)
  })
})
