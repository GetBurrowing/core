import { describe, it, expect } from "vitest"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { createPluginHook, pluginScriptUrl } from "../../js/hooks/plugin_hook.js"

// A minimal element: dataset plus closest() over a parent chain.
function element(dataset = {}, parent = null) {
  return {
    dataset: { ...dataset },
    parent,
    closest(selector) {
      const key = selector.match(/^\[data-(.+)\]$/)[1].replace(/-([a-z])/g, (_, c) => c.toUpperCase())
      let node = this
      while (node) {
        if (node.dataset[key] !== undefined) return node
        node = node.parent
      }
      return null
    },
  }
}

// What LiveView binds `this` to: the element plus the hook's own methods.
function context(hook, el) {
  const ctx = Object.create(hook)
  ctx.el = el
  ctx.pushEvent = () => {}
  return ctx
}

describe("pluginScriptUrl", () => {
  it("builds the plugin's script URL, cache-busted with the host's load time", () => {
    const host = element({ pluginV: "1733300000" })
    const el = element({ plugin: "sheets", hook: "Grid" }, host)
    expect(pluginScriptUrl(el)).toBe("/plugin-assets/sheets/plugin.js?v=1733300000")
  })

  it("refuses a plugin name outside the loader's shape", () => {
    for (const plugin of ["../x", "Sheets", "a/b", "", "x".repeat(33)]) {
      expect(pluginScriptUrl(element({ plugin, hook: "Grid" }))).toBe(null)
    }
  })

  it("drops a stamp that is not digits", () => {
    const el = element({ plugin: "sheets", pluginV: "1?x=y" })
    expect(pluginScriptUrl(el)).toBe("/plugin-assets/sheets/plugin.js")
  })
})

describe("PluginHook", () => {
  // The hook map pulls in every hook and the `@extensions` esbuild alias,
  // which vitest does not resolve, so the registration is read from source.
  it("is registered in core's hook map under PluginHook", () => {
    const index = readFileSync(fileURLToPath(new URL("../../js/hooks/index.js", import.meta.url)), "utf8")
    expect(index).toMatch(/^import PluginHook from "\.\/plugin_hook"$/m)
    expect(index).toMatch(/^  PluginHook,$/m)
  })

  it("delegates every callback to module.hooks[data-hook] with this bound", async () => {
    const calls = []
    const impl = {}
    for (const name of ["mounted", "updated", "destroyed", "disconnected", "reconnected"]) {
      impl[name] = function () {
        calls.push([name, this])
      }
    }
    const urls = []
    const hook = createPluginHook(async (url) => {
      urls.push(url)
      return { hooks: { Grid: impl } }
    })
    const el = element({ plugin: "sheets", hook: "Grid", pluginV: "42" })
    const ctx = context(hook, el)

    expect(await ctx.mounted()).toBe(true)
    ctx.updated()
    ctx.disconnected()
    ctx.reconnected()
    ctx.destroyed()

    expect(urls).toEqual(["/plugin-assets/sheets/plugin.js?v=42"])
    expect(calls.map(([name]) => name)).toEqual([
      "mounted",
      "updated",
      "disconnected",
      "reconnected",
      "destroyed",
    ])
    for (const [, self] of calls) expect(self).toBe(ctx)
    expect(el.dataset.pluginJs).toBe("loaded")
  })

  it("marks the element failed when the import rejects", async () => {
    const hook = createPluginHook(async () => {
      throw new Error("404")
    })
    const el = element({ plugin: "sheets", hook: "Grid" })
    const ctx = context(hook, el)

    expect(await ctx.mounted()).toBe(false)
    expect(el.dataset.pluginJs).toBe("failed")
    // Nothing to delegate to: later callbacks are no-ops, never throws.
    ctx.updated()
    ctx.destroyed()
  })

  it("puts data-plugin-js back after a patch clears it (loaded and failed)", async () => {
    const loaded = createPluginHook(async () => ({ hooks: { Grid: {} } }))
    const el = element({ plugin: "sheets", hook: "Grid" })
    const ctx = context(loaded, el)
    expect(await ctx.mounted()).toBe(true)
    delete el.dataset.pluginJs
    ctx.updated()
    expect(el.dataset.pluginJs).toBe("loaded")
    delete el.dataset.pluginJs
    ctx.reconnected()
    expect(el.dataset.pluginJs).toBe("loaded")

    const failing = createPluginHook(async () => {
      throw new Error("404")
    })
    const el2 = element({ plugin: "sheets", hook: "Grid" })
    const ctx2 = context(failing, el2)
    expect(await ctx2.mounted()).toBe(false)
    delete el2.dataset.pluginJs
    ctx2.updated()
    expect(el2.dataset.pluginJs).toBe("failed")
  })

  it("marks the element failed when the module has no hook of that name", async () => {
    const hook = createPluginHook(async () => ({ hooks: { Other: {} } }))
    const el = element({ plugin: "sheets", hook: "Grid" })
    expect(await context(hook, el).mounted()).toBe(false)
    expect(el.dataset.pluginJs).toBe("failed")
  })

  it("never imports for an invalid plugin name", async () => {
    let imported = false
    const hook = createPluginHook(async () => {
      imported = true
      return { hooks: {} }
    })
    const el = element({ plugin: "../core", hook: "Grid" })
    expect(await context(hook, el).mounted()).toBe(false)
    expect(imported).toBe(false)
    expect(el.dataset.pluginJs).toBe("failed")
  })

  it("does not run the plugin's mounted when destroyed before the import resolved", async () => {
    let release
    const gate = new Promise((resolve) => (release = resolve))
    let mounted = false
    const hook = createPluginHook(async () => {
      await gate
      return { hooks: { Grid: { mounted: () => (mounted = true) } } }
    })
    const ctx = context(hook, element({ plugin: "sheets", hook: "Grid" }))
    const pending = ctx.mounted()
    ctx.destroyed()
    release()
    expect(await pending).toBe(false)
    expect(mounted).toBe(false)
  })
})
