// Build guard: the Goal page's slider controller must NEVER enter js/app.js
// (task 01a2cdeb-95e6 stage 4). It is its own esbuild entry point (the
// `goal_slider` profile in config/config.exs), fetched by js/hooks/space_goal.js
// through js/lib/load_island.js when a Goal page opens. The un-split `platform`
// profile INLINES a dynamic import(), so a stray import edge would put it back
// in the bundle every page loads. This builds js/app.js exactly as the
// `platform` profile does and asserts on the bytes. The KB ceiling itself is
// guarded by no_excalidraw_in_app_bundle_test.mjs.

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

// Selectors only the controller reads.
const ISLAND_ONLY = ["[data-goal-slider]", "[data-goal-words]", "[data-goal-number]"];

test("js/app.js contains none of the goal_slider island", async () => {
  const app = await buildApp();
  for (const needle of ISLAND_ONLY) {
    assert.ok(!app.includes(needle), `js/app.js contains ${JSON.stringify(needle)}: the slider controller leaked into the main bundle`);
  }
  // Positive control: the loader is there, so absence above is a measurement.
  assert.ok(app.includes("__burrow_goal_slider"), "the SpaceGoal hook's loader is missing from app.js");
});

test("the goal_slider island does build, and it is where the controller lives", async () => {
  const island = await bundle("js/goal_slider_island.js");
  for (const needle of [...ISLAND_ONLY, "__burrow_goal_slider"]) {
    assert.ok(island.includes(needle), `the island does not contain ${JSON.stringify(needle)}`);
  }
  assert.ok(!island.includes("phoenix_live_view"), "the island must not carry LiveView");
});
