// The in-call strip's NATIVE-call controller (task 01a2ba9f stage 2), built
// SEPARATELY from js/app.js (esbuild profile `meeting_bar_native`) and
// fetched by js/hooks/meeting_bar.js through js/lib/load_island.js only
// inside the iOS app, when the native call owns the media and no call
// client is mounted. app.js sits at its size ceiling
// (test/no_excalidraw_in_app_bundle_test.mjs), so the controller lives here.
import { leave, toggleMic, watch } from "./lib/meeting_bar_native.js"

export { leave, toggleMic, watch }

if (typeof window !== "undefined") {
  window.__burrow_meeting_bar_native = { leave, toggleMic, watch }
}
