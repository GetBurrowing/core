// The phone call view's back (task 01a2ba9f stage 4), built SEPARATELY from
// js/app.js (esbuild profile `call_view_layer`) and fetched by the
// `CallViewLayer` hook (js/hooks/index.js) through js/lib/load_island.js.
// app.js sits at its size ceiling (test/no_excalidraw_in_app_bundle_test.mjs).
// Must not import dismissable_overlay.js: the hook passes `openLayer` in.
import { attach } from "./lib/call_view_layer.js"

export { attach }

if (typeof window !== "undefined") {
  window.__burrow_call_view_layer = attach
}
