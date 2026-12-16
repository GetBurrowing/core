// node --test test/*_test.mjs  (from the plugin folder)
import { test } from "node:test"
import assert from "node:assert/strict"

import {
  parseAddr,
  move,
  rangeAddrs,
  formatNumber,
  wireFor,
  startsEdit,
  hooks,
} from "../assets/plugin.js"

test("addresses inside A1..H20 parse; others do not", () => {
  assert.deepEqual(parseAddr("B7"), { col: 1, row: 7 })
  assert.deepEqual(parseAddr("H20"), { col: 7, row: 20 })
  for (const bad of ["I1", "A0", "A21", "b7", "", null]) assert.equal(parseAddr(bad), null)
})

test("arrow moves stay inside the sheet", () => {
  assert.equal(move("A1", -1, -1), "A1")
  assert.equal(move("B7", 0, 1), "B8")
  assert.equal(move("H20", 1, 1), "H20")
  assert.equal(move("C3", 1, 0), "D3")
})

test("a range lists its cells row by row, either corner first", () => {
  assert.deepEqual(rangeAddrs("B2:B6"), ["B2", "B3", "B4", "B5", "B6"])
  assert.deepEqual(rangeAddrs("B3:A2"), ["A2", "B2", "A3", "B3"])
  assert.deepEqual(rangeAddrs("C4"), ["C4"])
  assert.deepEqual(rangeAddrs("B2:Z99"), [])
})

test("numbers display with the viewer's separators", () => {
  assert.equal(formatNumber("1325", "en-US"), "1,325")
  assert.equal(formatNumber("1340", "de-DE"), "1.340")
  assert.equal(formatNumber("-4.5", "en-US"), "-4.5")
  assert.equal(formatNumber("0.30", "en-US"), "0.30")
  assert.equal(formatNumber("", "en-US"), "")
  assert.equal(formatNumber(undefined, "en-US"), "")
})

test("the live wire: a formula's inputs, or an input's range and result", () => {
  const formulas = [{ addr: "B7", range: "B2:B6" }]
  assert.deepEqual([...wireFor("B7", formulas)].sort(), ["B2", "B3", "B4", "B5", "B6"])
  assert.deepEqual([...wireFor("B3", formulas)].sort(), ["B2", "B4", "B5", "B6", "B7"])
  assert.deepEqual([...wireFor("C1", formulas)], [])
})

test("a printable key starts an edit; modified keys and named keys do not", () => {
  assert.equal(startsEdit({ key: "5" }), true)
  assert.equal(startsEdit({ key: "=" }), true)
  assert.equal(startsEdit({ key: "c", ctrlKey: true }), false)
  assert.equal(startsEdit({ key: "ArrowDown" }), false)
  assert.equal(startsEdit({ key: "Tab" }), false)
})

test("the module exports the Grid hook PluginHook looks up", () => {
  for (const cb of ["mounted", "updated", "destroyed"]) {
    assert.equal(typeof hooks.Grid[cb], "function")
  }
})
