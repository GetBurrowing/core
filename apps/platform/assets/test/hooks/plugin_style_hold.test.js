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

function mount(env, fetchFn = async () => ({ status: 200 })) {
  const hook = createPluginStyleHold({ doc: env.doc, fetchFn })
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
})
