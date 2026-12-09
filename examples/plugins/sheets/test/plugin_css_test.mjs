// Rule zero: plugin.css styles itself only with core's CSS custom
// properties, so a raw hex colour anywhere in it fails this test.
import { test } from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

const css = readFileSync(new URL("../assets/plugin.css", import.meta.url), "utf8")

test("plugin.css has no raw hex colour", () => {
  const hits = css.match(/#[0-9a-f]{3,8}/gi) || []
  assert.deepEqual(hits, [])
})

test("plugin.css names no colour functions with literal values", () => {
  const hits = css.match(/\b(rgba?|hsla?|oklch|oklab|lab|lch)\s*\(/gi) || []
  assert.deepEqual(hits, [])
})

test("the check is live: a hex colour would be caught", () => {
  assert.ok(/#[0-9a-f]{3,8}/i.test(css + "\n.x { color: #d7e6e7 }"))
})
