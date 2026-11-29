// Test helpers for the captured Claude Code sign-in fixtures
// (test/fixtures/terminal_claude_login_*.bin, task 01a22883 stage 1).
//
// `renderRows` is a small screen model, enough for these captures: printable
// text, CR, LF, cursor column/forward/up (CSI G, C, A) and every other escape
// sequence dropped (SGR, OSC 8 hyperlinks, DEC modes, DCS). It gives the rows
// the way xterm's buffer gives them to links.js: `{ text, isWrapped }` with
// trailing blanks trimmed. The CLI hard-breaks with CR CR LF, so no row is
// wrapped. `fakeTerm` wraps rows in the slice of xterm's public buffer API the
// island reads (buffer.active.getLine/length/baseY/viewportY, cols, rows).

import { readFileSync } from "node:fs"
import { resolve } from "node:path"
import { fileURLToPath } from "node:url"

const FIXTURES = resolve(fileURLToPath(new URL(".", import.meta.url)), "../../../test/fixtures")

export const FIXTURE = {
  short40: { file: "terminal_claude_login_40col.bin", cols: 40 },
  short48: { file: "terminal_claude_login_48col.bin", cols: 48 },
  long40: { file: "terminal_claude_login_long_40col.bin", cols: 40 },
}

export function fixtureText(name) {
  return readFileSync(resolve(FIXTURES, FIXTURE[name].file)).toString("utf8")
}

/** The full URI the fixture's OSC 8 links carry (placeholders, never a real value). */
export function fixtureUri(name) {
  return /\x1b\]8;[^;\x07]*;([^\x07]+)\x07/.exec(fixtureText(name))[1]
}

export function renderRows(text, cols) {
  const grid = [[]]
  let row = 0
  let col = 0
  const put = (ch) => {
    if (col >= cols) return
    while (grid.length <= row) grid.push([])
    grid[row][col++] = ch
  }
  for (let i = 0; i < text.length; ) {
    const ch = text[i]
    if (ch === "\x1b") {
      const rest = text.slice(i)
      let m
      if ((m = /^\x1b\[(\d*)([GCA])/.exec(rest))) {
        const n = Number(m[1] || 1)
        if (m[2] === "G") col = n - 1
        else if (m[2] === "C") col += n
        else row = Math.max(0, row - n)
      } else if (!(m = /^\x1b\][^\x07]*\x07/.exec(rest)) && !(m = /^\x1bP[\s\S]*?\x1b\\/.exec(rest))) {
        m = /^\x1b(\[[0-9;?<>$]*[A-Za-z~]|[78=>])/.exec(rest) ?? ["\x1b"]
      }
      i += m[0].length
      continue
    }
    if (ch === "\r") col = 0
    else if (ch === "\n") {
      row++
      while (grid.length <= row) grid.push([])
    } else put(ch)
    i += ch.length
  }
  return grid.map((cells) => ({
    text: Array.from({ length: cells.length }, (_, x) => cells[x] ?? " ")
      .join("")
      .trimEnd(),
    isWrapped: false,
  }))
}

export function fixtureRows(name) {
  return renderRows(fixtureText(name), FIXTURE[name].cols)
}

/** Break `text` into rows of `cols` chars: hard (CR LF, isWrapped false) or soft (isWrapped true). */
export function breakAt(text, cols, { soft = false } = {}) {
  const rows = []
  for (let i = 0; i < text.length; i += cols) rows.push({ text: text.slice(i, i + cols), isWrapped: soft && i > 0 })
  return rows
}

/** Just enough of xterm's buffer API over `rows` (ASCII text, one cell per char). */
export function fakeTerm(rows, cols, screenRows = 24) {
  const lines = rows.map(({ text, isWrapped }) => ({
    isWrapped,
    length: cols,
    translateToString: (trim) => (trim ? text.trimEnd() : text.padEnd(cols)),
    getCell: (x) => ({ getChars: () => (x < text.length && text[x] !== " " ? text[x] : ""), getWidth: () => 1 }),
  }))
  const baseY = Math.max(0, lines.length - screenRows)
  return {
    cols,
    rows: screenRows,
    buffer: { active: { length: lines.length, baseY, viewportY: baseY, getLine: (i) => lines[i] } },
  }
}
