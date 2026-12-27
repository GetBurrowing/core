// Build guard: the composer suggestion controller must NEVER enter js/app.js
// (task 01a2b499). It is its own esbuild entry point (the `compose_suggestion`
// profile in config/config.exs), fetched by js/hooks/compose_suggestion.js
// through js/lib/load_island.js when the first suggestion arrives. The
// un-split `platform` profile INLINES a dynamic import(), so a stray import
// edge would put it back in the bundle every page loads. This builds js/app.js
// exactly as the `platform` profile does and asserts on the bytes. The KB
// ceiling itself is guarded by no_excalidraw_in_app_bundle_test.mjs.

import { test } from "node:test";
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";

const ASSETS = resolve(fileURLToPath(new URL(".", import.meta.url)), "..");
const DEPS = resolve(ASSETS, "..", "deps");
const EXTRA = (process.env.NODE_PATH || "").split(":").filter(Boolean);

async function bundle(entry, extra = {}) {
  const result = await build({
    absWorkingDir: ASSETS,
    entryPoints: [entry],
    bundle: true,
    minify: true,
    target: "es2022",
    write: false,
    outdir: "out",
    nodePaths: [DEPS, ...EXTRA],
    ...extra,
  });
  return Buffer.from(result.outputFiles.find((f) => f.path.endsWith(".js")).contents).toString("utf8");
}

const buildApp = () =>
  bundle("js/app.js", {
    // app.js imports the colocated hooks from "phoenix-colocated/platform",
    // which `mix compile` writes into the build path. CI runs these guards
    // before compiling, so it stays external here.
    external: ["/fonts/*", "/images/*", "phoenix-colocated/*"],
    alias: { "@": ".", "@extensions": "./js/extensions/none.js" },
  });

// Strings only the suggestion controller ships: the chip it draws, its
// label and the attribute it paints ghost text from.
const ISLAND_ONLY = ["compose-suggestion-chip", "Use suggestion: ", "data-suggestion"];

test("js/app.js contains none of the compose_suggestion island", async () => {
  const app = await buildApp();
  for (const needle of ISLAND_ONLY) {
    assert.ok(!app.includes(needle), `js/app.js contains ${JSON.stringify(needle)}: the suggestion controller leaked into the main bundle`);
  }
  // Positive control: the loader and the hook are there, so absence above is a measurement.
  assert.ok(app.includes("__burrow_compose_suggestion"), "the compose_suggestion loader's global is missing from app.js");
  assert.ok(app.includes("composer_suggest_state"), "the ComposeSuggestion hook is missing from app.js");
});

test("the compose_suggestion island does build, and it is where the controller lives", async () => {
  const island = await bundle("js/compose_suggestion_island.js");
  for (const needle of ISLAND_ONLY) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(island.includes("__burrow_compose_suggestion"));
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
});
