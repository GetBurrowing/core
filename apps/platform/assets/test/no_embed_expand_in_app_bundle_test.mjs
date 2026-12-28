// Build guard: the expanded embed view must NEVER enter js/app.js (task
// 01a2ba1f). It is its own esbuild entry point (the `embed_expand` profile in
// config/config.exs), fetched by js/hooks/embed_canvas_scale.js through
// js/lib/load_island.js on the first tap of an embed's expand control. The
// un-split `platform` profile INLINES a dynamic import(), so a stray import
// edge would put it back in the bundle every page loads. This builds js/app.js
// exactly as the `platform` profile does and asserts on the bytes. The KB
// ceiling itself is guarded by no_excalidraw_in_app_bundle_test.mjs.
//
// The other half: the island must carry NO copy of js/lib/dismissable_overlay.js.
// That module holds the one list of open overlays; a second copy in the island
// would keep its own list, and Back would close the wrong layer. The hook
// passes `openLayer` and the close-bar class names in instead.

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
    metafile: true,
    outdir: "out",
    nodePaths: [DEPS, ...EXTRA],
    ...extra,
  });
  const js = Buffer.from(result.outputFiles.find((f) => f.path.endsWith(".js")).contents).toString("utf8");
  return { js, inputs: Object.keys(result.metafile.inputs) };
}

const buildApp = () =>
  bundle("js/app.js", {
    // app.js imports the colocated hooks from "phoenix-colocated/platform",
    // which `mix compile` writes into the build path. CI runs these guards
    // before compiling, so it stays external here.
    external: ["/fonts/*", "/images/*", "phoenix-colocated/*"],
    alias: { "@": ".", "@extensions": "./js/extensions/none.js" },
  });

// Strings only the expanded view ships: its marker attribute, its dialog
// label, its Close control's label and the viewport meta it injects.
const ISLAND_ONLY = ["data-embed-expand-overlay", "Expanded canvas", "Close expanded canvas", "user-scalable=yes"];

test("js/app.js contains none of the embed_expand island", async () => {
  const { js: app, inputs } = await buildApp();
  for (const needle of ISLAND_ONLY) {
    assert.ok(!app.includes(needle), `js/app.js contains ${JSON.stringify(needle)}: the expanded embed view leaked into the main bundle`);
  }
  assert.ok(!inputs.includes("js/lib/embed_expand.js"), "js/lib/embed_expand.js is in js/app.js's import graph");
  // Positive control: the loader and the hook are there, so absence above is a measurement.
  assert.ok(app.includes("__burrow_embed_expand"), "the embed_expand loader's global is missing from app.js");
  assert.ok(app.includes("[data-embed-expand]"), "the EmbedCanvasScale hook is missing from app.js");
});

test("the embed_expand island does build, and it is where the expanded view lives", async () => {
  const { js: island } = await bundle("js/embed_expand_island.js");
  for (const needle of ISLAND_ONLY) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(island.includes("__burrow_embed_expand"));
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
});

test("the embed_expand island carries no copy of dismissable_overlay.js (one overlay stack)", async () => {
  const { js: island, inputs } = await bundle("js/embed_expand_island.js");
  const copies = inputs.filter((p) => p.endsWith("dismissable_overlay.js"));
  assert.deepEqual(copies, [], `the island bundles ${copies.join(", ")}: a second overlay stack would break Back`);
  // Byte-level backstop for the same thing: strings only that module ships
  // (the history-entry field it writes, and the close-bar class names, which
  // the hook passes in).
  for (const needle of ["overlayDepth", "overlay-close-bar", "overlay-close-control"]) {
    assert.ok(!island.includes(needle), `the island contains ${JSON.stringify(needle)}: dismissable_overlay.js was bundled into it`);
  }
  // Positive control: app.js does carry it, so the absence above is a measurement.
  const { js: app } = await buildApp();
  assert.ok(app.includes("overlayDepth"), "dismissable_overlay.js is missing from app.js");
});
