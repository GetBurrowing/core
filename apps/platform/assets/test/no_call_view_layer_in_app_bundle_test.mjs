// Build guard: the phone call view's layer wiring must NEVER enter js/app.js
// (task 01a2ba9f stage 4). It is its own esbuild entry point (the
// `call_view_layer` profile in config/config.exs), fetched by the
// `CallViewLayer` hook (js/hooks/index.js) through js/lib/load_island.js.
// The un-split `platform` profile INLINES a dynamic import(), so a stray
// import edge would put it back in the bundle every page loads. The KB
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
    external: ["/fonts/*", "/images/*", "phoenix-colocated/*"],
    alias: { "@": ".", "@extensions": "./js/extensions/none.js" },
  });

const count = (haystack, needle) => haystack.split(needle).length - 1;

test("js/app.js contains none of the call_view_layer island's own code", async () => {
  const app = await buildApp();
  // Only the island's own strings: the hook's loader carries the name and
  // the global, never the minimize push or the ?call=open wait.
  assert.equal(count(app, "meeting-presence:minimized"), 1, "the island's minimize dispatch leaked into app.js");
  assert.ok(!app.includes("call=open(&|$)"), "the island's ?call=open wait leaked into app.js");
  // Positive control: the hook, its loader and global are in app.js.
  assert.ok(app.includes("CallViewLayer"), "the CallViewLayer hook is missing from app.js");
  assert.ok(app.includes("__burrow_call_view_layer"), "the call_view_layer loader's global is missing from app.js");
  assert.ok(app.includes('"call_view_layer"'), "the call_view_layer loader is missing from app.js");
});

test("the call_view_layer island builds, small, and it is where the wiring lives", async () => {
  const island = await bundle("js/call_view_layer_island.js");
  for (const needle of ["__burrow_call_view_layer", "call_view_minimize", "meeting-presence:minimized", "(max-width: 1023.98px)"]) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
  // It is handed openLayer; a bundled copy would be a second history owner.
  assert.ok(!island.includes("overlayDepth"), "the island must not import dismissable_overlay.js");
  assert.ok(island.length < 2048, `the island is ${island.length} bytes`);
});
