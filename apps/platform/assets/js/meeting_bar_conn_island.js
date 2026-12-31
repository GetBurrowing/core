// Whether the in-call strip's call is still reachable from this page (task
// 01a2ba9f stage 3), built SEPARATELY from js/app.js (esbuild profile
// `meeting_bar_conn`) and fetched by js/hooks/meeting_bar.js through
// js/lib/load_island.js when the strip mounts. app.js sits at its size
// ceiling (test/no_excalidraw_in_app_bundle_test.mjs), so the watcher lives
// here. Must not import dismissable_overlay.js.
//
// Stage 4 rides the same load: while the strip is mounted, `--call-strip-bottom`
// tells the phone's sheets where it ends (js/lib/call_strip_inset.js).
import { watch as watchConn } from "./lib/meeting_bar_conn.js"
import { trackStripInset } from "./lib/call_strip_inset.js"

export function watch(win, doc, push, opts) {
  const stopConn = watchConn(win, doc, push, opts)
  const stopInset = trackStripInset(win, doc)
  return () => {
    stopConn()
    stopInset()
  }
}

if (typeof window !== "undefined") {
  window.__burrow_meeting_bar_conn = { watch }
}
