// The expanded embed view (task 01a2ba1f), built SEPARATELY from js/app.js
// (esbuild profile `embed_expand`) and fetched by js/hooks/embed_canvas_scale.js
// through js/lib/load_island.js on the first tap of an embed's expand control.
// app.js sits at its size ceiling (test/no_excalidraw_in_app_bundle_test.mjs),
// so the view lives here.
//
// It imports nothing that carries state from app.js's modules: the hook passes
// dismissable_overlay.js's `openLayer` and close-bar class names in, so there
// is one overlay stack (test/no_embed_expand_in_app_bundle_test.mjs).
import { injectViewportMeta, openExpandView } from "./lib/embed_expand.js"

export { injectViewportMeta, openExpandView }

if (typeof window !== "undefined") {
  window.__burrow_embed_expand = { injectViewportMeta, openExpandView }
}
