// The captured `claude setup-token` sign-in bytes (task 01a22883 stage 1). These
// fixtures are what the CLI really writes, redacted, so later stages test the
// link code against the real layout rather than a guess at it. What they show:
// Ink HARD-breaks the URL at the terminal width (each row ends CR CR LF, so
// xterm's isWrapped is false on the continuation rows), and every row segment
// sits in its own OSC 8 hyperlink that carries the FULL URL.
//
// The last test guards the redaction: every query value and the OSC 8 id must
// be a run of the placeholder letter, so a real capture cannot be committed by
// mistake. Assertions report names and lengths only, never a value, because a
// real capture holds a live sign-in state and code challenge.
//
// TERMINAL_LOGIN_FIXTURE=<path>:<cols> adds one more file to check (used to
// show the placeholder test going red on an unredacted copy).

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const FIXTURES = resolve(fileURLToPath(new URL(".", import.meta.url)), "../../test/fixtures");
const PLACEHOLDER = "A";

const CASES = [
  { file: resolve(FIXTURES, "terminal_claude_login_40col.bin"), cols: 40 },
  { file: resolve(FIXTURES, "terminal_claude_login_48col.bin"), cols: 48 },
  { file: resolve(FIXTURES, "terminal_claude_login_long_40col.bin"), cols: 40 },
];
if (process.env.TERMINAL_LOGIN_FIXTURE) {
  const [file, cols] = process.env.TERMINAL_LOGIN_FIXTURE.split(":");
  CASES.push({ file, cols: Number(cols) });
}

const OSC8 = /\x1b\]8;([^;\x07\x1b]*);([^\x07\x1b]*)\x07/g;
const CSI = /\x1b\[[0-9;?]*[A-Za-z]/g;

/**
 * The OSC 8 link segments in `text` (bytes read as latin1): for each opened
 * link, its params, its URI, the visible text up to the closing `ESC]8;;BEL`,
 * and the bytes that follow the close.
 */
export function linkSegments(text) {
  const opens = [...text.matchAll(OSC8)];
  const segments = [];
  for (let k = 0; k < opens.length; k++) {
    const [whole, params, uri] = opens[k];
    if (uri === "") continue;
    const start = opens[k].index + whole.length;
    const close = opens[k + 1];
    assert.ok(close && close[2] === "", "an OSC 8 link is not closed by ESC]8;;BEL");
    const body = text.slice(start, close.index);
    const after = text.slice(close.index + close[0].length, close.index + close[0].length + 3);
    segments.push({ params, uri, visible: body.replace(CSI, ""), raw: body, after });
  }
  return segments;
}

/**
 * Names of the things in `segments` that are not placeholders: query values
 * (as `param <name>` or `query part <n>` when it has no `=`) and the OSC 8 id.
 * Names and lengths only, never the value.
 */
export function placeholderViolations(segments) {
  const only = (s) => s.length > 0 && [...s].every((c) => c === PLACEHOLDER);
  const bad = new Set();
  for (const { params, uri } of segments) {
    for (const kv of params.split(":")) {
      if (kv.startsWith("id=") && !only(kv.slice(3))) bad.add(`osc8 id (length ${kv.length - 3})`);
    }
    const q = uri.includes("?") ? uri.slice(uri.indexOf("?") + 1).split("#")[0] : "";
    if (q === "") continue;
    q.split("&").forEach((part, n) => {
      const eq = part.indexOf("=");
      const [name, value] = eq === -1 ? [`query part ${n}`, part] : [`param ${part.slice(0, eq)}`, part.slice(eq + 1)];
      if (!only(value)) bad.add(`${name} (length ${value.length})`);
    });
  }
  return [...bad];
}

test("the placeholder check finds a real value when one is there", () => {
  const seg = (params, uri) => ({ params, uri });
  assert.deepEqual(placeholderViolations([seg("id=AAAAAA", "https://x.example/a?code=AAAA&state=AAAA")]), []);
  assert.deepEqual(placeholderViolations([seg("id=AAAAAA", "https://x.example/a?code=AAAA&state=AbAA")]), [
    "param state (length 4)",
  ]);
  assert.deepEqual(placeholderViolations([seg("id=x1AAAA", "https://x.example/a?AAAzAA")]), [
    "osc8 id (length 6)",
    "query part 0 (length 6)",
  ]);
});

for (const { file, cols } of CASES) {
  const name = file.split("/").pop();
  const text = readFileSync(file).toString("latin1");
  const segments = linkSegments(text);

  test(`${name}: spans the sign-in prompt`, () => {
    assert.ok(text.includes("Browser didn't open?"), "missing the 'Browser didn't open?' line");
    assert.ok(text.includes("Paste"), "missing the 'Paste code here' line");
  });

  test(`${name}: the URL is >= 2 OSC 8 segments sharing one URI and one id`, () => {
    assert.ok(segments.length >= 2, `${segments.length} OSC 8 segments`);
    assert.equal(new Set(segments.map((s) => s.uri)).size, 1, "segments carry different URIs");
    assert.equal(new Set(segments.map((s) => s.params)).size, 1, "segments carry different ids");
    assert.ok(segments[0].params.startsWith("id="), "the OSC 8 link has no id");
  });

  test(`${name}: the visible row texts concatenate to that URI`, () => {
    const joined = segments.map((s) => s.visible).join("");
    assert.ok(joined === segments[0].uri, `rows join to ${joined.length} chars, URI is ${segments[0].uri.length}`);
    assert.ok(/^https:\/\//.test(segments[0].uri), "the URI is not https");
  });

  test(`${name}: every row is hard-broken with CR CR LF, row 1 filled to ${cols} cols`, () => {
    segments.forEach((s, i) => assert.equal(s.after, "\r\r\n", `segment ${i} is not followed by CR CR LF`));
    assert.equal(segments[0].visible.length, cols, "row 1 is not the capture width");
    segments.slice(0, -1).forEach((s, i) => assert.equal(s.visible.length, cols, `row ${i + 1} is not full`));
    assert.ok(segments.at(-1).visible.length <= cols, "the last row is wider than the capture");
  });

  test(`${name}: every query value and the OSC 8 id is a placeholder`, () => {
    assert.deepEqual(placeholderViolations(segments), [], "real values in the fixture");
  });
}
