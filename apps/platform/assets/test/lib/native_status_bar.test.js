import { describe, it, expect } from "vitest"
import { readFileSync } from "node:fs"
import { EVENT, installNativeStatusBar } from "../../js/lib/native_status_bar.js"

const source = (path) => readFileSync(new URL(path, import.meta.url), "utf8")

function page({ platform = "ios", theme = "dark", setStyle } = {}) {
  const calls = []
  const root = { theme, getAttribute: (name) => (name === "data-theme" ? root.theme : null) }
  const win = new EventTarget()
  win.Capacitor = {
    getPlatform: () => platform,
    Plugins: { SystemBars: { setStyle: setStyle || ((options) => (calls.push(options), Promise.resolve())) } },
  }
  return { calls, root, win, doc: { documentElement: root } }
}

describe("the native status bar", () => {
  it("follows every theme change at once, in both directions", () => {
    const { calls, root, win, doc } = page()
    installNativeStatusBar(win, doc)
    root.theme = "light"
    win.dispatchEvent(new Event(EVENT))
    root.theme = "dark"
    win.dispatchEvent(new Event(EVENT))
    expect(calls).toEqual(["DARK", "LIGHT", "DARK"].map((style) => ({ style })))
  })

  it("does nothing in a browser, on Android, or without the plugin or a theme", () => {
    for (const platform of ["web", "android"]) {
      const other = page({ platform })
      installNativeStatusBar(other.win, other.doc)
      expect(other.calls).toEqual([])
    }
    const old = page()
    delete old.win.Capacitor.Plugins.SystemBars
    expect(() => installNativeStatusBar(old.win, old.doc)).not.toThrow()
    const bare = page({ theme: null })
    installNativeStatusBar(bare.win, bare.doc)
    expect(bare.calls).toEqual([])
  })

  it("survives a plugin that throws or rejects", async () => {
    for (const setStyle of [() => { throw new Error("no") }, () => Promise.reject(new Error("no"))]) {
      const { win, doc } = page({ setStyle })
      expect(() => installNativeStatusBar(win, doc)).not.toThrow()
      await Promise.resolve()
    }
  })

  it("is installed by app.js, on the event the theme-boot script fires", () => {
    expect(source("../../js/app.js")).toMatch(/^installNativeStatusBar\(window, document\)$/m)
    expect(source("../../../lib/platform_web/components/layouts/root.html.heex")).toContain(`new CustomEvent("${EVENT}"`)
  })
})
