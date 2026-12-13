// The one way the web asks a native shell to open the app's own page in its
// Settings (task 01a23377 stage 3). Burrow iOS: BurrowVoice.openSettings()
// opens UIApplication.openSettingsURLString (blocked notifications). The
// Mac app: BurrowVoice.openSettings({pane}) (the meeting device panel's
// "Open System Settings").

/**
 * Call `plugin.openSettings(args)`. Returns true when the call was made;
 * `onFail` runs when there is no such method, the bridge throws, or its
 * promise rejects (then after the return, so a caller can drop its control).
 */
export function openNativeSettings(plugin, args, onFail = () => {}) {
  if (!plugin || typeof plugin.openSettings !== "function") {
    onFail()
    return false
  }
  let result
  try {
    result = args === undefined ? plugin.openSettings() : plugin.openSettings(args)
  } catch (_e) {
    onFail()
    return false
  }
  if (result && typeof result.then === "function") result.then(null, () => onFail())
  return true
}

/** The iOS shell's BurrowVoice plugin, or null anywhere else (a browser, Android). */
export function iosVoicePlugin(win = globalThis.window) {
  const cap = win && win.Capacitor
  if (!cap || typeof cap.getPlatform !== "function" || cap.getPlatform() !== "ios") return null
  const voice = cap.Plugins && cap.Plugins.BurrowVoice
  return voice && typeof voice.openSettings === "function" ? voice : null
}

/**
 * "Open iOS Settings" beside blocked notifications: Burrow's notification
 * settings (BurrowVoice.openSettings `target: "notifications"` opens
 * UIApplication.openNotificationSettingsURLString), not the Settings root.
 */
export function openIosNotificationSettings(win = globalThis.window) {
  return openNativeSettings(iosVoicePlugin(win), { target: "notifications" })
}
