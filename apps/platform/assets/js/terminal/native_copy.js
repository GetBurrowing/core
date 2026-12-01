// The Burrow iOS app's native clipboard (task 01a22883): BurrowNativePlugin's
// `copyText`, found the way native_tab_bar.js finds tabBarState. Null in a
// browser and in an app build older than copyText, so the caller falls back
// to a tap ("Copy full link").

/** The plugin when it has copyText, else null. */
export function copyPlugin(win = globalThis.window) {
  const cap = win?.Capacitor
  if (!cap?.isNativePlatform?.()) return null
  const plugin = cap.Plugins?.BurrowNative || cap.Plugins?.SuiteNative
  if (!plugin || typeof plugin.copyText !== "function") return null
  return plugin
}

/**
 * `(text) -> Promise<bool>` through the native clipboard, or null without one.
 * True only when the app says it copied (it refuses while in the background);
 * a rejection (a method the app does not implement) is false.
 */
export function nativeCopier(win = globalThis.window) {
  const plugin = copyPlugin(win)
  if (!plugin) return null
  return async (text) => {
    try {
      const reply = await plugin.copyText({ text })
      return reply?.copied === true
    } catch {
      return false
    }
  }
}
