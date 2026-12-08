import { describe, it, expect, vi, beforeEach, afterEach } from "vitest"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import {
  createPluginStyleHold,
  classifyFailure,
  HOLD_MS,
  HOLD_BOUND_MS,
  LOADING_LINE_MS,
} from "../../js/hooks/plugin_style_hold.js"

// Minimal stand-ins: the hook reads attributes, link sheets and events only.
function link(role, href, { applied = false } = {}) {
  const listeners = {}
  return {
    dataset: { role },
    sheet: applied ? {} : null,
    getAttribute: (name) => (name === "href" ? href : null),
    addEventListener(type, fn) {
      ;(listeners[type] ||= []).push(fn)
    },
    removeEventListener(type, fn) {
      listeners[type] = (listeners[type] || []).filter((f) => f !== fn)
    },
    fire(type) {
      if (type === "load") this.sheet = {}
      for (const fn of [...(listeners[type] || [])]) fn()
    },
    count: (type) => (listeners[type] || []).length,
  }
}

function element(attrs = {}) {
  const attributes = { ...attrs }
  return {
    attributes,
    hasAttribute: (name) => name in attributes,
    querySelector: () => null,
    querySelectorAll: () => [],
  }
}

function setup(links, { holding = true, headKit = null } = {}) {
  const line = element({ "data-role": "plugin-loading" })
  const host = element({ "aria-busy": "true" })
  host.querySelectorAll = () => links
  host.querySelector = (selector) => (selector.includes("plugin-loading") ? line : null)
  const el = element(holding ? { "data-plugin-hold": "" } : {})
  el.parentElement = host
  const doc = {
    activeElement: null,
    body: {},
    head: { querySelector: () => headKit },
  }
  const pushes = []
  const jsCalls = []
  return { el, host, line, doc, pushes, jsCalls }
}

function mount(env, fetchFn = async () => ({ status: 200 }), deps = {}) {
  const hook = createPluginStyleHold({ doc: env.doc, fetchFn, win: undefined, perf: undefined, ...deps })
  const ctx = Object.create(hook)
  ctx.el = env.el
  ctx.pushEvent = (event, payload) => env.pushes.push([event, payload.state])
  ctx.js = () => ({
    removeAttribute(node, name) {
      env.jsCalls.push(["remove", name])
      delete node.attributes[name]
    },
    setAttribute(node, name, value) {
      env.jsCalls.push(["set", name])
      node.attributes[name] = value
    },
  })
  ctx.mounted()
  return ctx
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0))

describe("timings", () => {
  it("are the values the server's inline backstop uses", () => {
    expect(LOADING_LINE_MS).toBe(400)
    expect(HOLD_MS).toBe(3000)
    expect(HOLD_BOUND_MS).toBe(15000)
  })

  it("is registered in core's hook map", () => {
    const index = readFileSync(fileURLToPath(new URL("../../js/hooks/index.js", import.meta.url)), "utf8")
    expect(index).toMatch(/^import PluginStyleHold from "\.\/plugin_style_hold"$/m)
    expect(index).toMatch(/^  PluginStyleHold,$/m)
  })
})

describe("PluginStyleHold", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  it("(a) TIMEOUT: releases with slow at 3 s, error at 15 s, late on a later load", () => {
    const css = link("plugin-css", "/plugin-assets/sheets/plugin.css?v=1")
    const env = setup([css])
    mount(env)

    vi.advanceTimersByTime(HOLD_MS - 1)
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(true)
    expect(env.pushes).toEqual([])

    vi.advanceTimersByTime(1)
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(false)
    expect(env.host.hasAttribute("aria-busy")).toBe(false)
    expect(env.line.attributes.hidden).toBe("")
    expect(env.pushes).toEqual([["plugin_styles", "slow"]])

    vi.advanceTimersByTime(HOLD_BOUND_MS - HOLD_MS)
    expect(env.pushes).toEqual([
      ["plugin_styles", "slow"],
      ["plugin_styles", "error"],
    ])

    css.fire("load")
    expect(env.pushes.at(-1)).toEqual(["plugin_styles", "late"])
    expect(env.pushes).toHaveLength(3)
  })

  it("(a) a load between 3 s and 15 s pushes late and no error", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css])
    mount(env)
    vi.advanceTimersByTime(HOLD_MS)
    css.fire("load")
    vi.advanceTimersByTime(HOLD_BOUND_MS)
    expect(env.pushes).toEqual([
      ["plugin_styles", "slow"],
      ["plugin_styles", "late"],
    ])
  })

  it("loads before the timeout: released with loaded once both links apply", () => {
    const kit = link("plugin-kit-css", "/plugin-kit/kit.css?v=a")
    const css = link("plugin-css", "/p.css")
    const env = setup([kit, css])
    mount(env)
    css.fire("load")
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(true)
    kit.fire("load")
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(false)
    expect(env.pushes).toEqual([["plugin_styles", "loaded"]])
    vi.advanceTimersByTime(HOLD_BOUND_MS)
    expect(env.pushes).toEqual([["plugin_styles", "loaded"]])
  })

  describe("(b) FAILURE", () => {
    beforeEach(() => vi.useRealTimers())

    it("error + HEAD 404 is missing, released at once", async () => {
      const css = link("plugin-css", "/p.css")
      const env = setup([css])
      const heads = []
      mount(env, async (href, opts) => {
        heads.push([href, opts.method, opts.cache])
        return { status: 404 }
      })
      css.fire("error")
      await flush()
      expect(heads).toEqual([["/p.css", "HEAD", "no-store"]])
      expect(env.el.hasAttribute("data-plugin-hold")).toBe(false)
      expect(env.pushes).toEqual([["plugin_styles", "missing"]])
    })

    it("error + HEAD 500 is error", async () => {
      const css = link("plugin-css", "/p.css")
      const env = setup([css])
      mount(env, async () => ({ status: 500 }))
      css.fire("error")
      await flush()
      expect(env.el.hasAttribute("data-plugin-hold")).toBe(false)
      expect(env.pushes).toEqual([["plugin_styles", "error"]])
    })

    it("error + a fetch that throws is error", async () => {
      const css = link("plugin-css", "/p.css")
      const env = setup([css])
      mount(env, async () => {
        throw new TypeError("network")
      })
      css.fire("error")
      await flush()
      expect(env.pushes).toEqual([["plugin_styles", "error"]])
    })

    it("classifyFailure answers missing only for a 404", async () => {
      expect(await classifyFailure("/x", async () => ({ status: 404 }))).toBe("missing")
      expect(await classifyFailure("/x", async () => ({ status: 503 }))).toBe("error")
      expect(await classifyFailure("/x", async () => ({ status: 200 }))).toBe("error")
    })
  })

  it("(c) already-applied sheets release synchronously in mounted with no timer", () => {
    const kit = link("plugin-kit-css", "/plugin-kit/kit.css?v=a")
    const css = link("plugin-css", "/p.css", { applied: true })
    const headKit = { sheet: {}, getAttribute: () => "/plugin-kit/kit.css?v=a" }
    const env = setup([kit, css], { headKit })
    const ctx = mount(env)
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(false)
    expect(env.pushes).toEqual([["plugin_styles", "loaded"]])
    expect(ctx.timers).toEqual([])
    expect(vi.getTimerCount()).toBe(0)
  })

  it("(c) the head kit link counts only with the same href", () => {
    const kit = link("plugin-kit-css", "/plugin-kit/kit.css?v=new")
    const headKit = { sheet: {}, getAttribute: () => "/plugin-kit/kit.css?v=old" }
    const env = setup([kit], { headKit })
    mount(env)
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(true)
    expect(env.pushes).toEqual([])
  })

  it("does nothing when the wrapper is not held (a full page load)", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css], { holding: false })
    mount(env)
    expect(env.pushes).toEqual([])
    expect(env.jsCalls).toEqual([])
    expect(vi.getTimerCount()).toBe(0)
    expect(css.count("load")).toBe(0)
  })

  it("(d) destroyed clears the timers and listeners", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css])
    const ctx = mount(env)
    expect(vi.getTimerCount()).toBe(2)
    expect(css.count("load")).toBe(1)
    ctx.destroyed()
    expect(vi.getTimerCount()).toBe(0)
    expect(css.count("load")).toBe(0)
    vi.advanceTimersByTime(HOLD_BOUND_MS)
    expect(env.pushes).toEqual([])
  })

  it("F3c: after late, the host scrolls so the leaf in view keeps its offset", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css])
    const scrollListeners = []
    env.host.scrollTop = 0
    env.host.getBoundingClientRect = () => ({ top: 100 })
    env.host.addEventListener = (type, fn) => type === "scroll" && scrollListeners.push(fn)
    env.host.removeEventListener = () => {}
    // A container (moves with the line above) and a leaf inside it (moves
    // with the restyle too). Positions are viewport tops.
    const geometry = { container: 60, leaf: 160 }
    const container = { childElementCount: 1, getBoundingClientRect: () => ({ top: geometry.container, bottom: 5000 }) }
    const leaf = {
      childElementCount: 0,
      isConnected: true,
      getBoundingClientRect: () => ({ top: geometry.leaf, bottom: geometry.leaf + 20 }),
    }
    env.el.querySelectorAll = () => [container, leaf]
    const ctx = mount(env)
    let reply = null
    ctx.pushEvent = (event, payload, onReply) => {
      env.pushes.push([event, payload.state])
      reply = onReply
    }

    vi.advanceTimersByTime(HOLD_MS)
    // The person scrolls; the leaf now sits 60px below the host's top.
    for (const fn of scrollListeners) fn()
    expect(ctx.anchor.node).toBe(leaf)
    expect(ctx.anchor.offset).toBe(60)

    // The late stylesheet pushes the leaf down 300px; the line leaving pulls it up 40px.
    css.fire("load")
    expect(env.pushes.at(-1)).toEqual(["plugin_styles", "late"])
    geometry.leaf += 300 - 40
    reply()
    expect(env.host.scrollTop).toBe(260)
  })

  it("F3c with the sticky line up: the anchor is the first leaf below the line, not one hidden under it", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css])
    const scrollListeners = []
    env.host.scrollTop = 0
    env.host.getBoundingClientRect = () => ({ top: 100 })
    env.host.addEventListener = (type, fn) => type === "scroll" && scrollListeners.push(fn)
    env.host.removeEventListener = () => {}
    // The sticky line covers the host's top 53px (100..153).
    const notice = { getBoundingClientRect: () => ({ top: 100, bottom: 153 }) }
    const line = env.line
    env.host.querySelector = (selector) =>
      selector.includes("plugin-style-notice") ? notice : selector.includes("plugin-loading") ? line : null
    // Rows are viewport tops; `hidden` sits under the line, `seen` is the
    // first row the person sees.
    const geometry = { hidden: 120, seen: 168 }
    const row = (key) => ({
      childElementCount: 0,
      isConnected: true,
      getBoundingClientRect: () => ({ top: geometry[key], bottom: geometry[key] + 24 }),
    })
    const hidden = row("hidden")
    const seen = row("seen")
    env.el.querySelectorAll = () => [hidden, seen]
    const ctx = mount(env)
    let reply = null
    ctx.pushEvent = (event, payload, onReply) => {
      env.pushes.push([event, payload.state])
      reply = onReply
    }

    vi.advanceTimersByTime(HOLD_MS)
    for (const fn of scrollListeners) fn()
    expect(ctx.anchor.node).toBe(seen)
    expect(ctx.anchor.offset).toBe(68)

    // The late sheet: each row above `seen` grows (hidden 24px -> 49px),
    // and the line leaving pulls everything up 53px.
    css.fire("load")
    expect(env.pushes.at(-1)).toEqual(["plugin_styles", "late"])
    geometry.hidden += 0 - 53
    geometry.seen += 25 - 53
    reply()
    // `seen` is now 40px below the host's top; scrolling the host up by 28px
    // puts it back at 68px, where the person saw it.
    expect(env.host.scrollTop).toBe(-28)
  })

  it("(item 4) a revisit is still held until the new link applies: an earlier fetch of the URL is not taken as applied", () => {
    // Releasing on an earlier fetch painted the content bare for the
    // frames the new link element took to apply (measured on a revisit).
    const css = link("plugin-css", "/plugin-assets/sheets/plugin.css?v=1")
    const env = setup([css])
    const perf = { now: () => 0, getEntriesByName: () => [{ responseStatus: 200 }] }
    mount(env, undefined, { perf })
    expect(env.el.hasAttribute("data-plugin-hold")).toBe(true)
    expect(env.pushes).toEqual([])
    css.fire("load")
    expect(env.pushes).toEqual([["plugin_styles", "loaded"]])
  })

  it("(item 1) a full load's timers count from the navigation start", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css])
    env.el.dataset = { holdEntry: "load" }
    const perf = { now: () => 2500, getEntriesByName: () => [] }
    mount(env, undefined, { perf })
    vi.advanceTimersByTime(499)
    expect(env.pushes).toEqual([])
    vi.advanceTimersByTime(1)
    expect(env.pushes).toEqual([["plugin_styles", "slow"]])
    vi.advanceTimersByTime(HOLD_BOUND_MS - HOLD_MS)
    expect(env.pushes.at(-1)).toEqual(["plugin_styles", "error"])
  })

  it("(item 1) a live navigation's timers count from the mount", () => {
    const css = link("plugin-css", "/p.css")
    const env = setup([css])
    env.el.dataset = { holdEntry: "live" }
    const perf = { now: () => 2500, getEntriesByName: () => [] }
    mount(env, undefined, { perf })
    vi.advanceTimersByTime(HOLD_MS - 1)
    expect(env.pushes).toEqual([])
    vi.advanceTimersByTime(1)
    expect(env.pushes).toEqual([["plugin_styles", "slow"]])
  })

  describe("(item 1) a full load whose stylesheet settled before the hook mounted", () => {
    beforeEach(() => vi.useRealTimers())

    it("a failure the dead render recorded is handled at mount", async () => {
      const css = link("plugin-css", "/p.css")
      const env = setup([css])
      const win = { __pkCss: { "/p.css": "error" } }
      mount(env, async () => ({ status: 404 }), { win })
      await flush()
      expect(env.el.hasAttribute("data-plugin-hold")).toBe(false)
      expect(env.pushes).toEqual([["plugin_styles", "missing"]])
    })

    it("a load the dead render recorded releases at mount", () => {
      const css = link("plugin-css", "/p.css")
      const env = setup([css])
      mount(env, undefined, { win: { __pkCss: { "/p.css": "load" } } })
      expect(env.pushes).toEqual([["plugin_styles", "loaded"]])
    })
  })

  describe("(item 5) back/forward lands on the host position this entry was left at", () => {
    function history(state, path = "/m/sheets") {
      const h = {
        state,
        replaceState(next) {
          h.state = next
        },
      }
      return { history: h, location: { pathname: path, search: "" } }
    }

    it("saves the host's scrollTop on this history entry as the person scrolls", () => {
      const env = setup([], { holding: false })
      let onScroll = null
      env.host.addEventListener = (type, fn) => type === "scroll" && (onScroll = fn)
      env.host.removeEventListener = () => {}
      const win = history({ type: "patch", id: "x" })
      mount(env, undefined, { win })
      env.host.scrollTop = 600
      onScroll()
      vi.advanceTimersByTime(200)
      expect(win.history.state).toEqual({ type: "patch", id: "x", pluginHostScroll: { path: "/m/sheets", top: 600 } })
    })

    it("restores it after the release on a held mount", () => {
      const css = link("plugin-css", "/p.css")
      const env = setup([css])
      env.host.addEventListener = () => {}
      env.host.removeEventListener = () => {}
      env.host.scrollTop = 0
      const win = history({ pluginHostScroll: { path: "/m/sheets", top: 600 } })
      mount(env, undefined, { win })
      expect(env.host.scrollTop).toBe(0)
      css.fire("load")
      expect(env.host.scrollTop).toBe(600)
    })

    it("restores it at once on a mount that is not held, and never across pages", () => {
      const env = setup([], { holding: false })
      env.host.addEventListener = () => {}
      env.host.scrollTop = 0
      mount(env, undefined, { win: history({ pluginHostScroll: { path: "/m/sheets", top: 600 } }) })
      expect(env.host.scrollTop).toBe(600)

      const other = setup([], { holding: false })
      other.host.addEventListener = () => {}
      other.host.scrollTop = 0
      mount(other, undefined, { win: history({ pluginHostScroll: { path: "/m/other", top: 600 } }) })
      expect(other.host.scrollTop).toBe(0)
    })

    it("keeps trying on the next frames while the plugin's content has not arrived yet", () => {
      const env = setup([], { holding: false })
      env.host.addEventListener = () => {}
      // A host that clamps scrollTop to what its content allows.
      let max = 0
      let top = 0
      Object.defineProperty(env.host, "scrollTop", {
        get: () => top,
        set: (v) => {
          top = Math.min(v, max)
        },
      })
      const frames = []
      mount(env, undefined, {
        win: history({ pluginHostScroll: { path: "/m/sheets", top: 600 } }),
        raf: (fn) => frames.push(fn),
      })
      expect(top).toBe(0)
      frames.shift()()
      expect(top).toBe(0)
      max = 2000 // the nested view joined
      frames.shift()()
      expect(top).toBe(600)
      expect(frames).toEqual([])
    })
  })
})
