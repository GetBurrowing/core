// Links in the terminal, found in the browser from xterm's rendered buffer.
//
// Pure functions: no DOM, no network, no logging. Nothing here reads the byte
// stream (session.js never inspects output); the island hands us rows it read
// back from `term.buffer.active`, and a link found here leaves the browser only
// when the person taps Open or Copy.

/**
 * The pattern xterm's web links addon used (addon-web-links 0.12.0,
 * WebLinksAddon.ts), with `;` added to the characters a link may not end on.
 * The island's tap (linkSpans) and Copy (findLastUrl) both use it, over the same
 * joined rows, so what is tappable and what Copy takes agree.
 */
export const URL_REGEX =
  /(https?|HTTPS?):[/]{2}[^\s"'!*(){}|\\^<>`]*[^\s"':;,.!?{}|\\^~[\]`()<>]/

/** True only for an absolute http: or https: URL. */
export function isWebUrl(text) {
  if (typeof text !== "string") return false
  try {
    const { protocol } = new URL(text)
    return protocol === "http:" || protocol === "https:"
  } catch {
    return false
  }
}

// The characters a URL_REGEX match may hold anywhere but its last place.
const URL_BODY = `[^\\s"'!*(){}|\\\\^<>\`]`
// A link that runs to the end of the text: its last row may be cut anywhere.
const URL_AT_END = new RegExp(`(?:https?|HTTPS?):[/]{2}${URL_BODY}*$`)
// A row that is one run of URL characters from column 0, and not a new link.
const URL_TOKEN_ROW = new RegExp(`^${URL_BODY}+$`)
const STARTS_LINK = /^(https?|HTTPS?):[/]{2}/

/**
 * Rebuild logical lines from buffer rows, with where each came from.
 * Returns `[{ text, parts: [{ row, start, length, skip }] }]`: `row` indexes
 * `rows`, `start` is the offset in the line where that row's text begins, and
 * `skip` is how many characters of the row (a quote gutter) are not in the line.
 */
export function joinRowSpans(rows, cols) {
  const lines = []
  let lastRow = null
  ;(rows ?? []).forEach((row, i) => {
    const text = row?.text ?? ""
    const line = lines[lines.length - 1]
    const cont = line && !row?.isWrapped ? continuesLink(line.text, lastRow, text, cols) : null
    if (line && row?.isWrapped) {
      line.parts.push({ row: i, start: line.text.length, length: text.length, skip: 0 })
      line.text += text
    } else if (cont) {
      line.parts.push({ row: i, start: line.text.length, length: cont.text.length, skip: cont.skip })
      line.text += cont.text
    } else {
      lines.push({ text, parts: [{ row: i, start: 0, length: text.length, skip: 0 }] })
    }
    lastRow = text
  })
  return lines
}

// A quote gutter the CLI draws at the start of a row inside a quoted block
// (`▎ `, `│ `): one box-drawing or block-element character and one space,
// optionally indented.
const GUTTER = /^ *[\u2500-\u259F] /

/**
 * A HARD break: the CLI printed a newline because the link reached the edge,
 * so xterm does not mark the next row as wrapped. Only the layout says the rows
 * are one link. Join `next` onto the line when the row above it is filled to
 * the last column (trailing spaces aside), a link runs to that column, and
 * `next` is one run of URL characters from column 0 (not a word with a space,
 * not a prompt, not a link of its own), and the joined link still parses as
 * http(s).
 *
 * Two things around that run are layout, not text, and are set aside first:
 * trailing spaces (tmux pads a short last row with real spaces, which
 * `translateToString(true)` keeps) and a leading quote gutter (`▎ `, when the
 * link sits in a quoted block). What is left must still be one URL-token run,
 * so a sentence after the link (it has spaces) is never swallowed.
 *
 * Returns `{ text, skip }` (the part to append and how many characters of the
 * row precede it) or null.
 */
function continuesLink(lineText, lastRow, next, cols) {
  if (!(cols > 0) || typeof lastRow !== "string" || trimEnd(lastRow).length !== cols) return null
  const gutter = GUTTER.exec(next)
  const skip = gutter ? gutter[0].length : 0
  const rest = trimEnd(next.slice(skip))
  if (!URL_TOKEN_ROW.test(rest) || STARTS_LINK.test(rest)) return null
  const m = URL_AT_END.exec(lineText)
  return m !== null && isWebUrl(m[0] + rest) ? { text: rest, skip } : null
}

const trimEnd = (s) => s.replace(/ +$/, "")

/**
 * Rebuild logical lines from buffer rows. `rows` are `{ text, isWrapped }`, as
 * read from `buffer.getLine(i)` (`translateToString(true)` and `isWrapped`). A
 * wrapped row continues the row above it, so a link that wraps on a narrow
 * screen comes back whole. With `cols` (the terminal width), a link the
 * program itself broke at the width is joined too; without it, only wrapped
 * rows are.
 */
export function joinWrappedRows(rows, cols) {
  return joinRowSpans(rows, cols).map((line) => line.text)
}

/**
 * Every http(s) link in `rows`, as `{ url, from: { row, offset }, to: { row, offset } }`
 * with `to.offset` exclusive. A link joined from several rows spans them.
 */
export function linkSpans(rows, cols) {
  const out = []
  const rex = new RegExp(URL_REGEX.source, "g")
  for (const line of joinRowSpans(rows, cols)) {
    rex.lastIndex = 0
    let m
    while ((m = rex.exec(line.text))) {
      if (!isWebUrl(m[0])) continue
      // The row holding `index`; an end offset belongs to the row it closes.
      const at = (index, end) => {
        let part = line.parts[0]
        for (const p of line.parts) if (end ? p.start < index : p.start <= index) part = p
        return { row: part.row, offset: index - part.start + part.skip }
      }
      out.push({ url: m[0], from: at(m.index, false), to: at(m.index + m[0].length, true) })
    }
  }
  return out
}

/** The last http(s) link in `lines` (an array of logical lines), or null. */
export function findLastUrl(lines) {
  let last = null
  const rex = new RegExp(URL_REGEX.source, "g")
  for (const line of lines ?? []) {
    if (typeof line !== "string") continue
    rex.lastIndex = 0
    let m
    while ((m = rex.exec(line))) {
      if (isWebUrl(m[0])) last = m[0]
    }
  }
  return last
}

/**
 * The host a link really goes to. WHATWG parsing drops any `user@` part and
 * returns a non-ASCII host in its `xn--` form. Null when it does not parse.
 */
export function hostLabel(url) {
  if (!isWebUrl(url)) return null
  const host = new URL(url).hostname
  return host === "" ? null : host
}

/**
 * Shorten a host from the START, keeping its end (the part that names who owns
 * it): `…ai.evil.example`. The result is at most `maxChars` long, ellipsis included.
 */
export function ellipsizeStart(host, maxChars) {
  if (typeof host !== "string") return ""
  if (!(maxChars >= 2) || host.length <= maxChars) return host
  return "…" + host.slice(host.length - (maxChars - 1))
}
