// Coming back to a call this page already holds (task 01a2bd9f stage 1),
// built SEPARATELY from js/app.js (esbuild profile `meeting_return`) and
// fetched by js/hooks/meeting_client.js through js/lib/load_island.js when
// the call client mounts. app.js sits at its size ceiling
// (test/no_excalidraw_in_app_bundle_test.mjs), so the logic lives here.
import { attach } from "./lib/meeting_return.js"

export { attach }

if (typeof window !== "undefined") {
  window.__burrow_meeting_return = { attach }
}
