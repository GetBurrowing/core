// Build guard: Excalidraw must NEVER enter js/app.js.
//
// Excalidraw + React is ~4.7 MB minified against ~700 KB for the entire
// application bundle. The whole point of building it as a separate esbuild
// entry point (the `excalidraw` profile in config/config.exs) is that no page
// pays for it until the whiteboard is opened. A single stray import edge —
// including an `await import(...)`, which the un-split `platform` esbuild
// profile INLINES into the one output file — would undo that while still
// looking lazy in the source.
//
// So this builds js/app.js exactly as the `platform` profile does and asserts
// on the bytes, not on the import graph as written.
//
// This guard was verified to FAIL under a mutation: adding a top-level
// `import "@excalidraw/excalidraw"` to js/app.js made both assertions fire
// (bundle grew to ~8.2 MB and contained "excalidraw"). A guard that has only
// ever passed proves nothing.

import { test } from "node:test";
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const ASSETS = resolve(HERE, "..");

// Mirrors `config :esbuild, platform: [args: ...]` in config/config.exs.
// Keep in sync — if the profile changes, this guard must build the same thing
// the profile does or it is measuring a bundle nobody ships.
//
// Raised from 800 KB to 896 KB by task 01a0dbd6 stage 4 (multiplayer
// game_stream canvas), measured with this file's own build: app.js was
// 810,955 bytes at e1956158 and 825,043 with the roster strip, per-pad slots
// and the input router (the game_stream hook family went from 20,992 to
// 35,069 bytes bundled). The ceiling exists to catch an island leaking in
// (Excalidraw put app.js at ~8.2 MB under the recorded mutation), which 896 KB
// still does by a factor of nine; 14 KB of first-party hook code is not that.
// The structural alternative, if app.js keeps growing, is to load the
// game_stream hook (flag-gated, GAME_STREAM_ENABLED) as an island like
// emoji_island.js.
//
// Raised from 896 KB to 960 KB by task 01a166be (redesign press feedback):
// the WITH-Play app.js measured 919,154 bytes in CI run 39929391456, 1,650
// over 896 KB, after nav_pending.js and top_bar.js (optimistic tab swap,
// pending pulse, rollback toast) landed as first-party code. Task 01a1557a-997a
// (Burrow redesign 10: composer chip field and in-flow @mention list) made the
// same raise independently: with-Play app.js measured 929,835 bytes against
// feat/redesign f61f50e31's 914,453 (+15,382: the contenteditable
// compose_input hook and lib/mention_field.js). Both are first-party hook code.
// Same reasoning as above: 960 KB still catches an island leak (~8.2 MB) by a
// factor of eight.
//
// Task 01a13ca2 (Burrow iOS hybrid video, companion connection) raised the
// ceiling on main from 896 KB to 912 KB, measured in CI with the with-Play
// build: main was 909,510 bytes at d6577958 and the task branch was 919,160
// bytes. That is first-party meeting hook code (the companion Room,
// per-person grouping, and the sharer label and its share-end teardown), not
// an island. When main was merged into feat/redesign the higher 960 KB
// ceiling was kept; it covers both sides' first-party growth.
//
// Raised from 960 KB to 976 KB by task 01a1557a-eab7 (Burrow redesign 20:
// Voice tab): the WITH-Play app.js measured 985,543 bytes in CI run
// 40159455936, 2,503 over 960 KB, after hooks/voice_tab.js (hold-to-talk,
// transcript, floor release) and hooks/voice_context.js landed as first-party
// code. livekit-client was already in the bundle via the meeting hooks, so
// this is hook code, not an island; 976 KB still catches the ~8.2 MB leak.
//
// Raised from 976 KB to 992 KB by task 01a1557b-05ac (Burrow redesign 25:
// desktop drag-reorder for pinned rows): the WITH-Play app.js measured
// 1,001,643 bytes in CI run 40233103398, 2,219 over 976 KB, after
// hooks/pinned_reorder.js (drag, Alt+arrow keys, undo burst) landed as
// first-party hook code with no new dependency. 992 KB still catches the
// ~8.2 MB leak.
//
// Raised from 992 KB to 1008 KB by task 01a19ea6 (Meeting invites: Copy link
// for a per-person guest link): the WITH-Play app.js measured 1,015,996
// bytes in CI run 41574482771, 188 over 992 KB, after
// hooks/copy_to_clipboard.js gained the copied/failed result classes and
// the aria-live announcement as first-party hook code with no new
// dependency. 1008 KB still catches the ~8.2 MB leak.
//
// Raised from 1008 KB to 1024 KB by the meetings reconnect fix (GetBurrowing
// core PR #142, kite/meetings-reconnect): the WITH-Play app.js measured
// 1,035,455 bytes in CI run 42745078039, 3,263 over 1008 KB, after
// hooks/meeting_client.js gained the reconnect state machine (Reconnecting
// banner, one automatic rejoin, the lost state with Rejoin/Leave, and the
// deliberate-leave guard on meeting_left). Measured with esbuild --minify:
// the hook grew from 29,405 to 33,193 bytes, first-party code with no new
// dependency. 1024 KB still catches the ~8.2 MB leak.
//
// Raised from 1024 KB to 1056 KB by task 01a1ccd4 (install switcher at the
// Burrow icon): the WITH-Play app.js measured 1,068,465 bytes in CI run
// 43147207267 (PR #157), 19,889 over 1024 KB, after hooks/install_switch_web.js,
// hooks/switcher_connected.js and lib/install_switch_store.js (the shared web
// switcher dropdown, browser-held install list, CORS unread). Main measured
// 1,041,163 before it. First-party hook code with no new dependency; the
// overage is past one 16 KB step, so two. 1056 KB still catches the ~8.2 MB leak.
//
// Raised from 1056 KB to 1088 KB by task 01a1e82a (meeting presence: in-call
// bar on every page, leave/stay guard, lock-screen card; PR #199): the
// WITH-Play app.js measured 1,098,033 bytes in CI run 44064649333, 16,689 over
// 1056 KB, after meeting_presence.js (toasts, full-load guard, beforeunload,
// rejoin intent) and meeting_media_session.js (Media Session lock-screen card,
// in-call tab title) joined the bundle. First-party code with no new
// dependency; the overage is past one 16 KB step, so two. 1088 KB still
// catches the ~8.2 MB leak.
//
// Raised from 1088 KB to 1120 KB by task 01a1f4c5 (Meetings: pick camera,
// microphone and speaker; PR #237): the WITH-Play app.js measured 1,145,065
// bytes in CI run 44652569036, 30,953 over 1088 KB, after lib/media_devices.js
// (the shared device layer) and hooks/meeting_device_panel.js (the Sound and
// video panel, unplug strap) joined the bundle, with the lobby preview, top
// bar and Voice tab hooks growing to use them. First-party code with no new
// dependency (livekit-client was already bundled); the overage is past one
// 16 KB step, so two. 1120 KB still catches the ~8.2 MB leak.
//
// Raised from 1120 KB to 1136 KB by task 01a1fa7c (iPhone Duo: tab bar and
// Back/Close in the side strip; PR #249): the WITH-Play app.js measured
// 1,148,511 bytes in CI run 44891585620, 1,631 over 1120 KB, after
// hooks/native_back.js (the Duo-gated native Back/Close bridge) joined the
// bundle. First-party code with no new dependency; the overage is under one
// 16 KB step, so one. 1136 KB still catches the ~8.2 MB leak.
//
// Raised from 1136 KB to 1137 KB by task 01a20fdd (Pocket TTS on iPhone, a
// do-not-merge prototype branch) when it merged main 70ec05bf (Calendar
// #294): main alone measured 1,163,135 bytes WITH Play in CI run 45655359846,
// 129 under 1136 KB, and the merged branch measured 1,163,947, 683 over. The
// overage is main's Calendar growth plus the 812 bytes of first-party Voice
// hook code the prototype already had in app.js (the island loader and its
// device wiring; without-modules 1,098,586 against main's 1,097,774). This
// round adds 0 bytes to app.js: its new JS is in the voice_native island.
// Moving the remaining device wiring into the island saves only about 500
// bytes, so one 1 KB step instead. 1137 KB still catches the ~8.2 MB leak.
//
// Raised from 1137 KB to 1144 KB by task 01a223a2 (meetings fallbacks; PR
// #304): the WITH-Play app.js measured 1,168,947 bytes in CI run 46256986992,
// 4,659 over 1137 KB, against main bc90e0c8's 1,163,947 in run 46221333953
// (without modules 1,103,586). The 5,000 bytes are first-party meeting code
// with no new dependency: lib/meeting_device_transcription.js (the device
// transcription tier), the device panel's tier lines and the transcript gap
// marker. Five 1 KB steps cover the overage; two more leave room for main's
// next merge. 1144 KB still catches the ~8.2 MB leak.
//
// Raised from 1144 KB to 1146 KB by task 01a241aa (runtime plugins): the
// WITH-Play app.js measured 1,171,618 bytes in CI run 47451645456, 162 over
// 1144 KB, after hooks/plugin_hook.js (the PluginHook a plugin page mounts)
// and lib/plugin_page_reload.js joined the bundle. First-party code with no
// new dependency. One 1 KB step covers the overage; one more leaves room for
// main's next merge. 1146 KB still catches the ~8.2 MB leak.
//
// Raised from 1146 KB to 1148 KB by task 01a2522a (System Settings wording
// for a blocked camera or mic in the Mac app): the WITH-Play app.js measured
// 1,174,339 bytes in CI run 47917382615, 835 over 1146 KB, against main
// 9af32dbc's 1,171,618 in run 47914250725. The 2,721 bytes are first-party
// hook code with no new dependency: DESKTOP_BLOCKED, blockedText, the Open
// System Settings button and the capabilities read in
// hooks/meeting_device_panel.js, used by hooks/meeting_lobby_preview.js. One
// 1 KB step covers the overage; one more leaves room for main's next merge.
// 1148 KB still catches the ~8.2 MB leak.
//
// Raised from 1148 KB to 1153 KB by task 01a25388 (plugin pages flash
// unstyled on first load): the WITH-Play app.js measured 1,179,096 bytes in
// CI run 48025216518, 3,544 over 1148 KB, against main 172da926's 1,174,339
// in run 48019262249. The 4,757 bytes are first-party hook code with no new
// dependency: hooks/plugin_style_hold.js (the PluginStyleHold hook that holds
// a plugin's content until its stylesheets apply, anchors the view on a late
// stylesheet and restores the host's scroll on back/forward). Four 1 KB steps
// cover the overage; one more leaves room for main's next merge. 1153 KB
// still catches the ~8.2 MB leak.
//
// Raised from 1153 KB to 1155 KB by task 01a23377 (iOS app polish before the
// App Store): the WITH-Play app.js measured 1,181,009 bytes in CI run
// 48689208061, 337 over 1153 KB; main's runs before it passed under 1153 KB.
// The added bytes are first-party hook code with no new dependency:
// hooks/flash_auto_dismiss.js (the error toast closes itself),
// hooks/open_native_settings.js with lib/open_native_settings.js (the Open
// iOS Settings control) and the agenda's scroll-gated paging in
// hooks/calendar_mobile.js. One 1 KB step covers the overage; one more
// leaves room for main's next merge. 1155 KB still catches the ~8.2 MB leak.
//
// Raised from 1155 KB to 1161 KB by task 01a296f2 (reconnect without the
// loop): the WITH-Play app.js measured 1,186,119 bytes in CI run
// 50744550560 (stage 1), 3,399 over 1155 KB. Measured locally with the
// without-modules build: main edb14122f 1,117,227, stage 1 1,120,758
// (+3,531), stage 2 1,121,768 (+1,010), so the with-Play bundle at stage 2 is
// about 1,187,129. The added bytes are first-party code with no new
// dependency: lib/offline_nav.js (hold a tap while the socket is down),
// lib/reconnect_now.js (reconnect at once on online/resume), and the
// nav_pending, in_app_links and reload_guard hooks for them. Five 1 KB steps
// cover the overage; one more leaves room for main's next merge. 1161 KB
// still catches the ~8.2 MB leak.
//
// Raised from 1161 KB to 1163 KB by the same task's stage 3 (hold back
// changes while offline): without modules the bundle measured 1,124,381
// bytes, +2,613 over stage 2, so the with-Play bundle is about 1,189,742,
// 878 over 1161 KB. The added bytes are first-party code with no new
// dependency: lib/offline_guard.js, lib/status_toast.js (attach_stage.js's
// toast, moved and given a surface variant) and the guardOffline() calls in
// the hooks. One 1 KB step covers the overage; one more leaves room for
// main's next merge. 1163 KB still catches the ~8.2 MB leak.
//
// Raised from 1163 KB to 1167 KB by the same task's stage 4 (catch up after a
// reconnect, plus holding phx-click JS navigate/patch while offline): without
// modules the bundle measured 1,128,402 bytes, +4,021 over stage 3, so the
// with-Play bundle is about 1,193,763, 2,851 over 1163 KB (the with-Play
// build has run 65,361 bytes above the without-modules build on this
// branch). The added bytes are first-party code with no new dependency:
// lib/catch_up.js and the offline_nav.js JS-command detection. Three 1 KB
// steps cover the overage; one more leaves room for main's next merge.
// 1167 KB still catches the ~8.2 MB leak.
//
// Raised from 1167 KB to 1169 KB by the same task's review fixes (reconnect
// at once after the LongPoll fallback, the escalation time floor, reopening
// collapsed threads): without modules the bundle measured 1,130,054 bytes,
// +1,652, so the with-Play bundle is about 1,195,415, 407 over 1167 KB.
// First-party code, no new dependency. One 1 KB step covers the overage;
// one more leaves room for main's next merge. 1169 KB still catches the
// ~8.2 MB leak.
//
// Raised from 1169 KB to 1173 KB by task 01a2abf4 (Phoenix 1.8.5 to the
// current 1.8 maintenance release): the newer client library is larger.
// Measured in CI, the with-Play bundle went from 1,195,381 bytes on main to
// 1,199,137, +3,756, which is 2,081 over 1169 KB; without modules it went
// from 1,130,020 to 1,133,776, the same +3,756. No new dependency and no
// island in the bundle: the growth is the library's own client code. Three
// 1 KB steps cover the overage; one more leaves room for main's next merge.
// 1173 KB still catches the ~8.2 MB leak.
//
// Raised from 1173 KB to 1189 KB (1,217,536 bytes) on 25 Dec 2026 by task
// 01a2ab9f (back in the app faster: one quiet reconnect, on the websocket):
// measured in CI, the with-Play bundle was 1,214,425 bytes on head a2fac1d4
// (run 51832877639), 13,273 over 1173 KB. First-party reconnect code (the
// way back from long polling, the wake timing readout), no new dependency
// and no island in the bundle. Sixteen 1 KB steps cover the overage and
// leave about 3 KB. Ticket 01a2ae93-d8e8-7000-bcd0-33b7bf9c96c1 trims the
// bundle; the ceiling is to be lowered again there. 1189 KB still catches
// the ~8.2 MB leak.
//
// Raised from 1189 KB to 1192 KB by task 01a2b499 (the composer suggests the
// next message): measured in CI, the with-Play bundle was 1,219,506 bytes on
// head 91115559 (run 52027268600), 1,970 over 1189 KB. First-party hook code
// (hooks/compose_suggestion.js and lib/compose_suggestion.js), no new
// dependency and no island in the bundle. Two 1 KB steps cover the overage;
// one more leaves room for main's next merge. 1192 KB still catches the
// ~8.2 MB leak.
const MAX_BYTES = 1192 * 1024;

// The profile also sets `env: %{"NODE_PATH" => [.../deps, build_path]}`, and
// that half was missing here until this commit. js/app.js has exactly three
// bare imports — "phoenix_html", "phoenix", "phoenix_live_view" — and all three
// are Elixir deps whose JS lives in apps/platform/deps, NOT in
// assets/node_modules. Without this the build threw `Could not resolve
// "phoenix"` and BOTH assertions below failed for a reason that had nothing to
// do with the bundle. esbuild's JS API does not read the NODE_PATH environment
// variable (only its CLI does), so the paths are passed explicitly.
//
// Consequence: this file needs `mix deps.get` to have run. That is why CI runs
// the JS suites inside the job that already fetched deps — see
// .github/workflows/ci.yml, "Run JS asset test suites".
const DEPS = resolve(ASSETS, "..", "deps");

// Both build flavours (ADR 0055, task 01a0ee08 stage 3). The `platform`
// profile aliases `@extensions` to js/extensions/none.js, the empty hook
// registry of the WITHOUT-modules build. A with-modules release host aliases
// it to the entry `mix platform.extensions.assets` generates; set
// BURROW_EXTENSIONS_JS to that file to run every assertion below against the
// WITH-modules bundle, and BURROW_EXTENSION_LITERAL to a string the module's
// hook is known to ship (the positive control for the absence check below).
// Unset, this is the without-modules build and nothing else
// changes.
const EXTENSIONS_ENV = process.env.BURROW_EXTENSIONS_JS;
const EXTENSIONS_JS = EXTENSIONS_ENV ? resolve(EXTENSIONS_ENV) : null;

// A string literal only Play's hook ships: the LiveView event its viewer
// pushes to attach (apps/game_stream/assets/js/hooks/game_stream.js). It must
// be absent from the without-modules bundle; BURROW_EXTENSION_LITERAL
// overrides it for another module.
const EXTENSION_LITERAL =
  process.env.BURROW_EXTENSION_LITERAL || "game_stream_attach";

async function buildAppBundle() {
  const result = await build({
    absWorkingDir: ASSETS,
    entryPoints: ["js/app.js"],
    bundle: true,
    minify: true,
    target: "es2022",
    write: false,
    outdir: "out",
    // app.js imports the colocated hooks from "phoenix-colocated/platform",
    // which `mix compile` writes into the build path. CI runs these guards
    // before compiling, so it stays external here (a few KB of hook code).
    external: ["/fonts/*", "/images/*", "phoenix-colocated/*"],
    alias: { "@": ".", "@extensions": EXTENSIONS_JS || "./js/extensions/none.js" },
    nodePaths: [DEPS],
  });

  const js = result.outputFiles.find((f) => f.path.endsWith(".js"));
  assert.ok(js, "esbuild produced no .js output for js/app.js");
  return js;
}

// The loader itself (js/lib/load_excalidraw.js) DOES ship in app.js — that is
// the point: it is the ~1 KB of code that fetches the island on demand. It
// necessarily names the island: the script URL it injects, the stylesheet URL,
// and the `window.__suite_excalidraw` global it resolves with all survive
// minification as string/property literals. Those three tokens are the loader's
// entire vocabulary, so we strip exactly them and then apply the original,
// unweakened check to everything that is left. Anything else spelling
// "excalidraw" in the bundle means the library itself got in.
//
// Added task 019fcfcf stage 3, when registering the MeetingWhiteboard hook put
// the loader on app.js's import graph for the first time. Verified this
// narrowing does NOT defang the guard: with a top-level
// `import "@excalidraw/excalidraw"` in js/app.js the test still fails on
// hundreds of surviving occurrences (and the KB ceiling below fires too).
const LOADER_TOKENS = [
  "/assets/js/excalidraw_island.js",
  "/assets/js/excalidraw_island.css",
  "__suite_excalidraw",
  // `api.Excalidraw` — the MeetingWhiteboard hook reading the component off
  // the island's frozen API object. A property READ survives minification;
  // the component it reads is still only inside the island bundle.
  ".excalidraw",
];

test("js/app.js bundle does not contain excalidraw", async () => {
  const js = await buildAppBundle();
  const raw = Buffer.from(js.contents).toString("utf8").toLowerCase();
  const text = LOADER_TOKENS.reduce(
    (acc, token) => acc.split(token.toLowerCase()).join(""),
    raw
  );

  assert.ok(
    !text.includes("excalidraw"),
    "js/app.js bundle contains the string 'excalidraw'. Excalidraw must stay in " +
      "the separate island entry point (js/excalidraw_island.js), loaded on " +
      "demand via js/lib/load_excalidraw.js. Check for a new import edge from " +
      "js/app.js or js/hooks/index.js — including a dynamic import(), which " +
      "the un-split `platform` esbuild profile inlines into app.js."
  );
});

test(`js/app.js bundle stays under ${MAX_BYTES / 1024} KB minified`, async (t) => {
  const js = await buildAppBundle();
  const bytes = js.contents.byteLength;
  const flavour = EXTENSIONS_JS ? `with modules (${EXTENSIONS_JS})` : "without modules";
  t.diagnostic(`app.js ${flavour}: ${bytes} bytes`);
  console.log(`[bundle-cap] app.js ${flavour}: ${bytes} bytes`);

  assert.ok(
    bytes < MAX_BYTES,
    `js/app.js bundle is ${bytes} bytes (${(bytes / 1024).toFixed(1)} KB), over the ` +
      `${MAX_BYTES} byte (${MAX_BYTES / 1024} KB) ceiling. Either something large was added to the ` +
      "application bundle, or a lazily-loaded island leaked into it."
  );
});

test("a module's hook is in app.js only when the build includes the module", async () => {
  const js = await buildAppBundle();
  const text = Buffer.from(js.contents).toString("utf8");

  if (EXTENSIONS_JS) {
    // Positive control: the literal survives minification, so its absence
    // below is a measurement and not a blind spot.
    assert.ok(
      text.includes(EXTENSION_LITERAL),
      `with-modules app.js lacks ${JSON.stringify(EXTENSION_LITERAL)}; the ` +
        "generated @extensions entry did not bring the module's hook in"
    );
  } else {
    assert.ok(
      !text.includes(EXTENSION_LITERAL),
      `without-modules app.js contains ${JSON.stringify(EXTENSION_LITERAL)}: a ` +
        "module's hook reached core's bundle. js/hooks/index.js must reach " +
        "module hooks only through the @extensions alias."
    );
  }
});
