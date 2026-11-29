// Links read back from xterm's buffer: what Open and Copy take (lastUrl) and
// what a tap opens (createLinkProvider). Both join rows the same way
// (links.js joinRowSpans with the terminal's width), so a link the program
// broke across rows is one link for both, and they agree on what it is.
//
// No DOM, no network, no logging. A link found here leaves the browser only
// through the `open` callback the island passes (openLink: window.open, http(s)
// only) or the clipboard, when the person taps.

import { findLastUrl, joinWrappedRows, linkSpans } from "./links.js"

// How far back the last link is looked for: the screen plus this many rows.
export const LINK_SCROLLBACK_ROWS = 200
// Rows read either side of a tapped row to find the whole link it is part of.
const TAP_WINDOW_ROWS = 40

/** Rows `from` .. `to` (exclusive) of the active buffer, as links.js reads them, and their lines. */
function readRows(term, from, to) {
  const buffer = term.buffer.active
  const rows = []
  const lines = []
  for (let i = Math.max(0, from); i < Math.min(to, buffer.length); i++) {
    const line = buffer.getLine(i)
    if (!line) continue
    rows.push({ text: line.translateToString(true), isWrapped: line.isWrapped, y: i })
    lines.push(line)
  }
  return { rows, lines }
}

/** The text on screen now: wrapped rows rejoined, trailing blank rows dropped. */
export function visibleText(term) {
  if (!term) return ""
  const top = term.buffer.active.viewportY
  const lines = joinWrappedRows(readRows(term, top, top + term.rows).rows)
  while (lines.length && lines[lines.length - 1].trim() === "") lines.pop()
  return lines.join("\n")
}

/** The last http(s) link in the bottom screen and the rows just above it. */
export function lastUrl(term) {
  if (!term) return null
  const base = term.buffer.active.baseY
  const { rows } = readRows(term, base - LINK_SCROLLBACK_ROWS, base + term.rows)
  return findLastUrl(joinWrappedRows(rows, term.cols))
}

/**
 * The cell column where string offset `index` of `line.translateToString()`
 * sits. A wide character fills two cells but one place in the string.
 */
function columnOf(line, index) {
  let seen = 0
  for (let x = 0; x < line.length; x++) {
    const cell = line.getCell(x)
    if (!cell || cell.getWidth() === 0) continue
    const n = cell.getChars().length || 1
    if (seen + n > index) return x
    seen += n
  }
  return Math.max(0, line.length - 1)
}

/**
 * An xterm link provider (term.registerLinkProvider) for http(s) links,
 * including ones broken across rows: every row of such a link is tappable and
 * opens the whole link through `open(event, url)`.
 */
export function createLinkProvider(term, open) {
  return {
    provideLinks(bufferLineNumber, callback) {
      const y = bufferLineNumber - 1
      const { rows, lines } = readRows(term, y - TAP_WINDOW_ROWS, y + TAP_WINDOW_ROWS + 1)
      const links = []
      for (const span of linkSpans(rows, term.cols)) {
        const a = rows[span.from.row]
        const b = rows[span.to.row]
        if (a.y > y || b.y < y) continue
        links.push({
          text: span.url,
          range: {
            start: { x: columnOf(lines[span.from.row], span.from.offset) + 1, y: a.y + 1 },
            end: { x: columnOf(lines[span.to.row], span.to.offset - 1) + 1, y: b.y + 1 },
          },
          activate: (event, url) => open(event, url),
        })
      }
      callback(links.length ? links : undefined)
    },
  }
}
