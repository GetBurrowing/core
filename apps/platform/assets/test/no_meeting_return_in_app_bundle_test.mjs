// Build guard: the call-return logic must NEVER enter js/app.js (task
// 01a2bd9f stage 1). It is its own esbuild entry point (the
// `meeting_return` profile in config/config.exs), fetched by
// js/hooks/meeting_client.js through js/lib/load_island.js when the call
// client mounts. The un-split `platform` profile INLINES a dynamic import(),
// so a stray import edge would put it back in the bundle every page loads.
// This builds js/app.js exactly as the `platform` profile does and asserts on
// the bytes. The KB ceiling itself is guarded by
// no_excalidraw_in_app_bundle_test.mjs.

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

// Strings only the island ships: its two pushes and its marker key.
const ISLAND_ONLY = ["native_call_live", "call_tab_held", "burrow:call-tab"];

test("js/app.js contains none of the meeting_return island's own code", async () => {
  const app = await buildApp();
  for (const needle of ISLAND_ONLY) {
    assert.ok(!app.includes(needle), `${JSON.stringify(needle)} leaked into app.js`);
  }
  // Positive control: the loader and its global are in app.js.
  assert.ok(app.includes("__burrow_meeting_return"), "the meeting_return loader's global is missing from app.js");
});

test("the meeting_return island builds, and it is where the logic lives", async () => {
  const island = await bundle("js/meeting_return_island.js");
  for (const needle of ISLAND_ONLY) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(island.includes("__burrow_meeting_return"));
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
  assert.ok(!island.includes("openLayer"), "the island must not import dismissable_overlay.js");
});
