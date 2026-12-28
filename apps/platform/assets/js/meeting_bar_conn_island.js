// Whether the in-call strip's call is still reachable from this page (task
// 01a2ba9f stage 3), built SEPARATELY from js/app.js (esbuild profile
// `meeting_bar_conn`) and fetched by js/hooks/meeting_bar.js through
// js/lib/load_island.js when the strip mounts. app.js sits at its size
// ceiling (test/no_excalidraw_in_app_bundle_test.mjs), so the watcher lives
// here. Must not import dismissable_overlay.js.
import { watch } from "./lib/meeting_bar_conn.js"

export { watch }

if (typeof window !== "undefined") {
  window.__burrow_meeting_bar_conn = { watch }
}
