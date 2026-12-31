// Where the in-call strip ends, for the sheets below lg (task 01a2ba9f
// stage 4). Built into the `meeting_bar_conn` island with the strip's
// reachability watcher, so it costs app.js nothing.
//
// The strip is in flow under the phone top bar; app.css raises it above
// every sheet and scrim below lg so it stays tappable, and caps a bottom
// sheet's height at the viewport minus `--call-strip-bottom` so a tall sheet
// sits below the strip rather than tucking its header under it.

export const VAR = "--call-strip-bottom"
export const STRIP_ID = "meeting-top-bar"

export function trackStripInset(win, doc) {
  const root = doc.documentElement
  const strip = doc.getElementById(STRIP_ID)
  if (!root || !strip) return () => {}
  const set = () => {
    const bottom = Math.max(0, Math.round(strip.getBoundingClientRect().bottom))
    root.style.setProperty(VAR, `${bottom}px`)
  }
  set()
  const RO = win.ResizeObserver
  const observer = RO ? new RO(set) : null
  if (observer) observer.observe(strip)
  win.addEventListener("resize", set)
  return () => {
    if (observer) observer.disconnect()
    win.removeEventListener("resize", set)
    root.style.removeProperty(VAR)
  }
}
