/**
 * The iOS app's status bar (clock, signal, battery) follows the page's theme
 * as soon as the theme changes.
 *
 * The app reads `<html data-theme>` itself only when a page load ends and
 * when the system appearance changes (then before the page has repainted),
 * so picking another mode inside the page left a white clock on a white page
 * until a restart.
 *
 * `SystemBars` is Capacitor's own plugin, part of every shipped build, so
 * this needs no app update. The theme-boot script in the root layout fires
 * `burrow:theme` after every change: a pick, another tab, and the system
 * appearance under "system".
 *
 * iOS ONLY. There the page itself lies under the clock. (On the iPhone Duo's
 * side strip the shipped app keeps the clock in the phone's look while the
 * bar shows, so this changes nothing there.) The Android app can draw its own
 * strips under the bars, in the phone's look: a clock in the page's look
 * would vanish there.
 */
export const EVENT = "burrow:theme"

export function installNativeStatusBar(win, doc) {
  const cap = win.Capacitor
  const bars = cap?.getPlatform?.() === "ios" && cap.Plugins?.SystemBars
  if (!bars?.setStyle) return
  const sync = async () => {
    const theme = doc.documentElement.getAttribute("data-theme")
    try {
      // DARK is a dark page, so light glyphs.
      if (theme) await bars.setStyle({ style: theme.toUpperCase() })
    } catch (_e) {
      // The app sets it itself at the next page load.
    }
  }
  win.addEventListener(EVENT, sync)
  sync()
}
