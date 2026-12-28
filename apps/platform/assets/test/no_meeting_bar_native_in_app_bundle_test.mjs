// Build guard: the in-call strip's native-call controller must NEVER enter
// js/app.js (task 01a2ba9f stage 2). It is its own esbuild entry point (the
// `meeting_bar_native` profile in config/config.exs), fetched by
// js/hooks/meeting_bar.js through js/lib/load_island.js only inside the iOS
// app. The un-split `platform` profile INLINES a dynamic import(), so a
// stray import edge would put it back in the bundle every page loads. This
// builds js/app.js exactly as the `platform` profile does and asserts on the
// bytes. The KB ceiling itself is guarded by no_excalidraw_in_app_bundle_test.mjs.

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

// Strings only the native controller ships: the event it reports and the
// plugin calls only it makes from the strip.
const ISLAND_ONLY = ["meeting_bar_native", "mediaChanged", "setMuted"];

test("js/app.js contains none of the meeting_bar_native island's own code", async () => {
  const app = await buildApp();
  // `meeting_bar_native` is also the loader's island NAME, so count the
  // event push instead: the island's report payload key.
  assert.ok(!app.includes('"meeting_bar_native",{'), "the native report push leaked into app.js");
  // Positive control: the loader and its global are in app.js.
  assert.ok(app.includes("__burrow_meeting_bar_native"), "the meeting_bar_native loader's global is missing from app.js");
});

test("the meeting_bar_native island builds, and it is where the controller lives", async () => {
  const island = await bundle("js/meeting_bar_native_island.js");
  for (const needle of ISLAND_ONLY) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(island.includes("__burrow_meeting_bar_native"));
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
  assert.ok(!island.includes("openLayer"), "the island must not import dismissable_overlay.js");
});
