// The Burrow iOS app's native copyText (task 01a22883), found the way
// native_tab_bar.js finds tabBarState; null in Safari and on older app builds.

import { describe, it, expect, vi } from "vitest"
import { copyPlugin, nativeCopier } from "../../js/terminal/native_copy.js"

const win = (plugins, native = true) => ({ Capacitor: { isNativePlatform: () => native, Plugins: plugins } })

describe("native copyText", () => {
  it("is null in a browser, off native, and on an app build without copyText", () => {
    expect(nativeCopier({})).toBe(null)
    expect(nativeCopier(win({ BurrowNative: { copyText: vi.fn() } }, false))).toBe(null)
    expect(nativeCopier(win({ SuiteNative: { tabBarState: vi.fn() } }))).toBe(null)
    expect(copyPlugin(win({}))).toBe(null)
  })

  it("prefers BurrowNative, falls back to SuiteNative, and is true only when the app says copied", async () => {
    const a = { copyText: vi.fn(async () => ({ copied: true })) }
    const b = { copyText: vi.fn(async () => ({ copied: false })) }
    expect(copyPlugin(win({ BurrowNative: a, SuiteNative: b }))).toBe(a)
    expect(await nativeCopier(win({ BurrowNative: a }))("https://x.example/")).toBe(true)
    expect(a.copyText).toHaveBeenCalledWith({ text: "https://x.example/" })
    expect(await nativeCopier(win({ SuiteNative: b }))("https://x.example/")).toBe(false)
  })

  it("a rejection (UNIMPLEMENTED on an older build) is false, not a throw", async () => {
    const p = { copyText: vi.fn(() => Promise.reject(new Error("UNIMPLEMENTED"))) }
    expect(await nativeCopier(win({ SuiteNative: p }))("https://x.example/")).toBe(false)
  })
})
