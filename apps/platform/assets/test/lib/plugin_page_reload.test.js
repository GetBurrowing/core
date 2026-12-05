import { describe, it, expect, vi } from "vitest"
import { installPluginPageReload, PLUGIN_RELOAD_EVENT } from "../../js/lib/plugin_page_reload.js"

/**
 * The runtime plugin page's Reload (ADR 0065 § 6). The button dispatches
 * `plugin:reload`; the page must reload in place, keeping the current URL
 * and its query, never navigate to the bare page path.
 */
function fakeWindow(href) {
  const listeners = {}
  return {
    listeners,
    location: { href, reload: vi.fn(), assign: vi.fn(), replace: vi.fn() },
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: (name, fn) => {
      if (listeners[name] === fn) delete listeners[name]
    },
  }
}

describe("installPluginPageReload", () => {
  it("listens for plugin:reload", () => {
    expect(PLUGIN_RELOAD_EVENT).toBe("plugin:reload")
  })

  it("reloads in place, keeping the URL and its query", () => {
    const win = fakeWindow("https://example.test/m/sheets?sheet=abc")
    installPluginPageReload(win)

    win.listeners[PLUGIN_RELOAD_EVENT]({ type: PLUGIN_RELOAD_EVENT })

    expect(win.location.reload).toHaveBeenCalledTimes(1)
    expect(win.location.assign).not.toHaveBeenCalled()
    expect(win.location.replace).not.toHaveBeenCalled()
    expect(win.location.href).toBe("https://example.test/m/sheets?sheet=abc")
  })

  it("uninstalls its listener", () => {
    const win = fakeWindow("https://example.test/m/sheets")
    const uninstall = installPluginPageReload(win)
    uninstall()
    expect(win.listeners[PLUGIN_RELOAD_EVENT]).toBeUndefined()
  })

  it("is a no-op without a window", () => {
    expect(() => installPluginPageReload(null)()).not.toThrow()
  })
})
