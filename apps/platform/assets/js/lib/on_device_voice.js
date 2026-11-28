// On-device Voice (task 01a20dc5 stage 3): the one seam between the Voice
// tab and the app's `BurrowVoice` plugin, on iOS
// (clients/ios/ios/App/App/Plugins/BurrowVoicePlugin.swift) and, since task
// 01a21e4a, Android
// (clients/android/android/app/src/main/java/com/koboai/burrow/voice/BurrowVoicePlugin.kt).
// Nothing here checks the platform: only that the plugin is there.
//
// `onDeviceVoiceCapability()` is the single question "can this client talk
// on the device?". It answers `available: false` for a browser, an older app
// build without the plugin (iPhone or Android: prod web is served to every
// installed build, and Capacitor rejects an unknown plugin or method), a
// phone whose on-device recognizer is unavailable, and on ANY throw or hang.
// The follow-up that shows Voice only on compatible phones calls this same
// function; this ticket hides Voice for nobody.
//
// The Burrow Mac app (task 01a22e19) is not Capacitor: it defines its own
// marker, `window.BurrowDesktop = {host: "macos", voiceBridge: 1, Plugins:
// {BurrowVoice}}`, with the same methods and events. It never forges
// `window.Capacitor`, because ~15 other modules key on isNativePlatform()
// and would switch to iPhone behaviour inside the Mac window. Inside the Mac
// app a missing plugin, a throw or a hang answers `bridge_missing` (never
// `no_plugin`, which means "a browser": the browser's server path), and the
// result carries `desktop: true`.

export const CAPABILITY_TIMEOUT_MS = 3000

const REASONS = [
  "os_too_old",
  "unavailable",
  "locale_unsupported",
  "speech_permission_denied",
  "assets_missing",
  // Mac only (task 01a22e19)
  "speech_permission_restricted",
  "mic_restricted",
  "no_input_device",
]

function capacitor(win) {
  const w = win || (typeof window !== "undefined" ? window : undefined)
  return w && w.Capacitor
}

function desktop(win) {
  const w = win || (typeof window !== "undefined" ? window : undefined)
  return w && w.BurrowDesktop
}

// True inside the Burrow Mac app, with or without a working plugin.
export function desktopHost(win) {
  const d = desktop(win)
  return !!d && typeof d === "object"
}

function usable(plugin) {
  return plugin && typeof plugin.capabilities === "function" ? plugin : null
}

function capacitorVoice(win) {
  const cap = capacitor(win)
  if (!cap || typeof cap.isNativePlatform !== "function") return null
  try {
    if (cap.isNativePlatform() !== true) return null
  } catch (_e) {
    return null
  }
  return usable(cap.Plugins && cap.Plugins.BurrowVoice)
}

function desktopVoice(win) {
  if (!desktopHost(win)) return null
  try {
    const d = desktop(win)
    return usable(d.Plugins && d.Plugins.BurrowVoice)
  } catch (_e) {
    return null
  }
}

// The `BurrowVoice` plugin inside the native app (Capacitor on iPhone and
// Android, `window.BurrowDesktop` in the Mac app), or null.
export function nativeVoice(win) {
  return capacitorVoice(win) || desktopVoice(win)
}

function timeout(promise, ms) {
  let timer
  const late = new Promise((_resolve, reject) => {
    timer = setTimeout(() => reject(new Error("capability timeout")), ms)
  })
  return Promise.race([promise, late]).finally(() => clearTimeout(timer))
}

// The plugin's `capabilities()` payload as {available, reason, locale,
// testBuild, micPermission, plugin}. `plugin` is set whenever the plugin
// answered (also when unavailable), so `assets_missing` can call prepare().
export function capabilityOf(caps, plugin) {
  if (!caps || typeof caps !== "object") return { available: false, reason: "unknown", plugin }
  const reason = REASONS.includes(caps.reason) ? caps.reason : caps.onDeviceSpeech === true ? null : "unknown"
  return {
    available: caps.onDeviceSpeech === true,
    reason,
    locale: typeof caps.locale === "string" ? caps.locale : null,
    testBuild: caps.testBuild === true,
    micPermission: typeof caps.micPermission === "string" ? caps.micPermission : null,
    // One-shot: the Voice control, Action button or widget had to open the
    // app, so the tab starts listening at once (task 01a21e75 stage 5).
    autoStart: caps.autoStart === true,
    plugin,
  }
}

const BRIDGE_MISSING = Object.freeze({ available: false, reason: "bridge_missing", desktop: true, plugin: null })

export async function onDeviceVoiceCapability(win, ms = CAPABILITY_TIMEOUT_MS) {
  const capacitorPlugin = capacitorVoice(win)
  const onDesktop = !capacitorPlugin && desktopHost(win)
  try {
    const plugin = nativeVoice(win)
    if (!plugin) return onDesktop ? { ...BRIDGE_MISSING } : { available: false, reason: "no_plugin", plugin: null }
    const cap = capabilityOf(await timeout(Promise.resolve(plugin.capabilities()), ms), plugin)
    return onDesktop ? { ...cap, desktop: true } : cap
  } catch (_e) {
    return onDesktop ? { ...BRIDGE_MISSING } : { available: false, reason: "error", plugin: null }
  }
}
