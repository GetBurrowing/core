// Build guard: the in-call strip's call-reachability watcher must NEVER
// enter js/app.js (task 01a2ba9f stage 3). It is its own esbuild entry point
// (the `meeting_bar_conn` profile in config/config.exs), fetched by
// js/hooks/meeting_bar.js through js/lib/load_island.js when the strip
// mounts. The un-split `platform` profile INLINES a dynamic import(), so a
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

const count = (haystack, needle) => haystack.split(needle).length - 1;

test("js/app.js contains none of the meeting_bar_conn island's own code", async () => {
  const app = await buildApp();
  // `"meeting_bar_conn"` is both the loader's island NAME and the event the
  // watcher pushes, so app.js may carry it exactly once (the loader). A
  // leaked watcher adds its push.
  assert.equal(count(app, '"meeting_bar_conn"'), 1, "the watcher's meeting_bar_conn push leaked into app.js");
  // Positive control: the loader and its global are in app.js.
  assert.ok(app.includes("__burrow_meeting_bar_conn"), "the meeting_bar_conn loader's global is missing from app.js");
});

test("the meeting_bar_conn island builds, small, and it is where the watcher lives", async () => {
  const island = await bundle("js/meeting_bar_conn_island.js");
  for (const needle of ['"meeting_bar_conn"', "__burrow_meeting_bar_conn", "livekit:room-disconnected", "meeting-connection-banner"]) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
  assert.ok(!island.includes("openLayer"), "the island must not import dismissable_overlay.js");
  // It reads the Room off window; it must not bundle livekit-client.
  assert.ok(island.length < 4096, `the island is ${island.length} bytes; did livekit-client get bundled?`);
});
