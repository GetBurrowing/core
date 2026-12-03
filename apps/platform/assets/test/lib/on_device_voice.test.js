import { describe, it, expect, vi } from "vitest"

/**
 * The capability seam (lib/on_device_voice.js) and the Burrow Mac app's
 * marker (task 01a22e19 stage 2). The Mac app defines
 * `window.BurrowDesktop = {host: "macos", voiceBridge: 1, Plugins:
 * {BurrowVoice}}` and never `window.Capacitor`. Inside it a missing plugin, a
 * throw or a hang is `bridge_missing` with `desktop: true`, NEVER
 * `no_plugin` (which is how a browser reads, and a browser takes the server
 * path). The Capacitor path answers exactly as before.
 */

import { desktopHost, nativeVoice, onDeviceVoiceCapability } from "../../js/lib/on_device_voice.js"

const READY = { onDeviceSpeech: true, reason: null, locale: "en-US", testBuild: false, micPermission: "granted", host: "macos" }

const plugin = (caps = READY) => ({ capabilities: vi.fn(() => Promise.resolve(caps)) })
const mac = (BurrowVoice) => ({ BurrowDesktop: { host: "macos", voiceBridge: 1, Plugins: BurrowVoice ? { BurrowVoice } : {} } })

describe("the Mac app's window.BurrowDesktop", () => {
  it("nativeVoice finds the desktop plugin", () => {
    const p = plugin()
    expect(nativeVoice(mac(p))).toBe(p)
    expect(desktopHost(mac(p))).toBe(true)
  })

  it("a ready Mac is available, tagged desktop", async () => {
    const p = plugin()
    expect(await onDeviceVoiceCapability(mac(p))).toMatchObject({
      available: true,
      reason: null,
      locale: "en-US",
      micPermission: "granted",
      desktop: true,
      plugin: p,
    })
  })

  for (const reason of ["mic_restricted", "no_input_device", "speech_permission_restricted", "os_too_old", "assets_missing"]) {
    it(`passes the Mac reason ${reason} through (never "unknown")`, async () => {
      const p = plugin({ onDeviceSpeech: false, reason, micPermission: "granted" })
      expect(await onDeviceVoiceCapability(mac(p))).toMatchObject({ available: false, reason, desktop: true, plugin: p })
    })
  }

  it("no plugin is bridge_missing, never no_plugin", async () => {
    const cap = await onDeviceVoiceCapability(mac(null))
    expect(cap).toEqual({ available: false, reason: "bridge_missing", desktop: true, plugin: null })
    expect(desktopHost(mac(null))).toBe(true)
  })

  it("a plugin without capabilities() is bridge_missing", async () => {
    expect(await onDeviceVoiceCapability(mac({ start() {} }))).toMatchObject({ reason: "bridge_missing", desktop: true })
  })

  it("a throw is bridge_missing", async () => {
    const p = { capabilities: () => Promise.reject(new Error("UNIMPLEMENTED")) }
    expect(await onDeviceVoiceCapability(mac(p))).toMatchObject({ available: false, reason: "bridge_missing", desktop: true })
    const sync = { capabilities: () => { throw new Error("boom") } }
    expect(await onDeviceVoiceCapability(mac(sync))).toMatchObject({ reason: "bridge_missing" })
  })

  it("a hang is bridge_missing after the timeout", async () => {
    const p = { capabilities: () => new Promise(() => {}) }
    expect(await onDeviceVoiceCapability(mac(p), 5)).toMatchObject({ available: false, reason: "bridge_missing", desktop: true })
  })

  it("never defines or needs window.Capacitor", async () => {
    const win = mac(plugin())
    await onDeviceVoiceCapability(win)
    expect(win.Capacitor).toBeUndefined()
  })
})

describe("the Capacitor path is unchanged", () => {
  const cap = (BurrowVoice, native = true) => ({
    Capacitor: { isNativePlatform: () => native, Plugins: BurrowVoice ? { BurrowVoice } : {} },
  })

  it("a browser is no_plugin, not desktop", async () => {
    expect(await onDeviceVoiceCapability({})).toEqual({ available: false, reason: "no_plugin", plugin: null })
    expect(desktopHost({})).toBe(false)
  })

  it("an older app build is no_plugin; a throw is error; a hang is error", async () => {
    expect(await onDeviceVoiceCapability(cap(null))).toEqual({ available: false, reason: "no_plugin", plugin: null })
    const throwing = { capabilities: () => Promise.reject(new Error("x")) }
    expect(await onDeviceVoiceCapability(cap(throwing))).toEqual({ available: false, reason: "error", plugin: null })
    const hanging = { capabilities: () => new Promise(() => {}) }
    expect(await onDeviceVoiceCapability(cap(hanging), 5)).toEqual({ available: false, reason: "error", plugin: null })
  })

  it("an iPhone that can talk is available with no desktop tag", async () => {
    const p = plugin({ onDeviceSpeech: true, reason: null, locale: "en-US", testBuild: true, micPermission: "granted" })
    const result = await onDeviceVoiceCapability(cap(p))
    expect(result).toMatchObject({ available: true, testBuild: true, plugin: p })
    expect(result.desktop).toBeUndefined()
  })

  it("the web inside Capacitor (not native) is no_plugin", async () => {
    expect(await onDeviceVoiceCapability(cap(plugin(), false))).toMatchObject({ reason: "no_plugin" })
  })
})
