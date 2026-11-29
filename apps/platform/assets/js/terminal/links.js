// Links in the terminal, found in the browser from xterm's rendered buffer.
//
// Pure functions: no DOM, no network, no logging. Nothing here reads the byte
// stream (session.js never inspects output); the island hands us rows it read
// back from `term.buffer.active`, and a link found here leaves the browser only
// when the person taps Open or Copy.

/**
 * The web links addon's own pattern (addon-web-links 0.12.0, WebLinksAddon.ts),
 * with `;` added to the characters a link may not end on. The island passes this
 * same pattern to the addon, so what is tappable and what Copy takes agree.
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

/**
 * Rebuild logical lines from buffer rows. `rows` are `{ text, isWrapped }`, as
 * read from `buffer.getLine(i)` (`translateToString(true)` and `isWrapped`). A
 * wrapped row continues the row above it, so a link that wraps on a narrow
 * screen comes back whole.
 */
export function joinWrappedRows(rows) {
  const lines = []
  for (const row of rows ?? []) {
    const text = row?.text ?? ""
    if (row?.isWrapped && lines.length > 0) lines[lines.length - 1] += text
    else lines.push(text)
  }
  return lines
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
