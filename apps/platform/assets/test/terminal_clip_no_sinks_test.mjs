// Source scan for the phone clipboard bar (task 01a225af stage 3). The link and
// the code pass through these two files, so neither may name a way out of the
// page: no logging, no network, no storage, no LiveView push. The island is
// not scanned (it legitimately pushes connection state to the LiveView); the
// vitest harness test/terminal/clip_bar_no_leak.test.js drives the real
// wiring with every sink instrumented instead.

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const ASSETS = resolve(fileURLToPath(new URL(".", import.meta.url)), "..");
const FILES = ["js/terminal/clip_bar.js", "js/terminal/links.js", "js/terminal/buffer_links.js"];
const SINKS = ["console.", "fetch(", "XMLHttpRequest", "sendBeacon", "localStorage", "sessionStorage", "indexedDB", "pushEvent"];

export function sinksIn(source) {
  return SINKS.filter((s) => source.includes(s));
}

test("the scan finds a sink when one is there", () => {
  assert.deepEqual(sinksIn("x; console.debug(text); fetch('/x')"), ["console.", "fetch("]);
  assert.deepEqual(sinksIn("const a = 1"), []);
});

for (const file of FILES) {
  test(`${file} names no logging, network, storage or LiveView sink`, () => {
    const source = readFileSync(resolve(ASSETS, file), "utf8");
    assert.ok(source.length > 500, `${file} read as empty`);
    assert.deepEqual(sinksIn(source), [], `${file} contains ${sinksIn(source).join(", ")}`);
  });
}
