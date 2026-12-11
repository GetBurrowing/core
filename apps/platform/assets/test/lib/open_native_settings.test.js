import { describe, it, expect } from "vitest"
import { openNativeSettings, iosVoicePlugin, openIosNotificationSettings } from "../../js/lib/open_native_settings.js"

/**
 * The one way the web asks a native shell to open the app's page in its
 * Settings (task 01a23377 stage 3): Burrow iOS's BurrowVoice.openSettings
 * (UIApplication.openSettingsURLString) for blocked notifications, and the
 * Mac app's BurrowVoice.openSettings({pane}) for the meeting device panel.
 */

function recorder({ reject = false, throws = false } = {}) {
  const calls = []
  return {
    calls,
    openSettings(...args) {
      calls.push(args)
      if (throws) throw new Error("bridge refused")
      return reject ? Promise.reject(new Error("no")) : Promise.resolve({ opened: true })
    },
  }
}

const iosWin = (plugin) => ({ Capacitor: { getPlatform: () => "ios", Plugins: { BurrowVoice: plugin } } })

describe("openNativeSettings", () => {
  it("calls BurrowVoice.openSettings on the iOS shell, and finds no plugin in a browser", () => {
    const voice = recorder()
    expect(iosVoicePlugin(iosWin(voice))).toBe(voice)
    expect(openNativeSettings(iosVoicePlugin(iosWin(voice)))).toBe(true)
    expect(voice.calls).toEqual([[]])

    expect(iosVoicePlugin({})).toBe(null)
    expect(iosVoicePlugin({ Capacitor: { getPlatform: () => "web", Plugins: { BurrowVoice: voice } } })).toBe(null)
    expect(iosVoicePlugin({ Capacitor: { getPlatform: () => "android", Plugins: { BurrowVoice: voice } } })).toBe(null)
  })

  it("passes the Mac app's pane through, and reports a refusal", async () => {
    const mac = recorder()
    expect(openNativeSettings(mac, { pane: "camera" })).toBe(true)
    expect(mac.calls).toEqual([[{ pane: "camera" }]])

    let failed = 0
    expect(openNativeSettings(recorder({ throws: true }), undefined, () => failed++)).toBe(false)
    expect(failed).toBe(1)
    expect(openNativeSettings(null, undefined, () => failed++)).toBe(false)
    expect(failed).toBe(2)
    expect(openNativeSettings(recorder({ reject: true }), undefined, () => failed++)).toBe(true)
    await new Promise((r) => setTimeout(r, 0))
    expect(failed).toBe(3)
  })

  it("the blocked-notifications control asks for the notification settings target", () => {
    const voice = recorder()
    expect(openIosNotificationSettings(iosWin(voice))).toBe(true)
    expect(voice.calls).toEqual([[{ target: "notifications" }]])
    expect(openIosNotificationSettings({})).toBe(false)
  })
})
