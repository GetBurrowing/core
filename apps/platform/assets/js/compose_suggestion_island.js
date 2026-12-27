// The composer's next-message suggestion controller (task 01a2b499), built
// SEPARATELY from js/app.js (esbuild profile `compose_suggestion`) and fetched
// by js/hooks/compose_suggestion.js through js/lib/load_island.js only when a
// suggestion first arrives. app.js sits at its size ceiling
// (test/no_excalidraw_in_app_bundle_test.mjs), so the controller lives here.
//
// It imports nothing that carries state from app.js's modules: the hook passes
// mention_field.js's `hydrate` / `serialize` in, so there is one copy of each.
import { ENTER_SENDS_SUGGESTION, keyAction, SuggestionController } from "./lib/compose_suggestion.js";

export { ENTER_SENDS_SUGGESTION, keyAction, SuggestionController };

if (typeof window !== "undefined") {
  window.__burrow_compose_suggestion = { ENTER_SENDS_SUGGESTION, keyAction, SuggestionController };
}
