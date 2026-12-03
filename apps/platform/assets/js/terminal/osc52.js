// OSC 52, a program setting the clipboard (task 01a22883). The Claude CLI's
// "c to copy" sends the whole URL this way, uncut by the column width
// (tmux passes it as `ESC ] 52 ; ; <base64> BEL`, an empty selection).
//
// Pure functions: no DOM, no logging. The decoded value is a credential; it
// is returned to the island and goes only to the clip bar.

import { isWebUrl } from "./links.js"

/** The largest link taken from OSC 52, in characters (the CLI's is 465). */
export const OSC52_MAX = 4096

/**
 * The http(s) link in an OSC 52 payload (`<selection>;<base64>`, what xterm's
 * registerOscHandler(52) is given), or null: a query (`?`), an empty or
 * oversized payload, base64 that does not decode as UTF-8, or anything that
 * is not one absolute http(s) URL is refused.
 */
export function osc52Link(data, max = OSC52_MAX) {
  if (typeof data !== "string") return null
  const at = data.indexOf(";")
  if (at < 0) return null
  const b64 = data.slice(at + 1).trim()
  if (b64 === "" || b64 === "?" || b64.length > Math.ceil(max / 3) * 4 + 4) return null
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(b64)) return null
  let text
  try {
    const bin = atob(b64)
    const bytes = Uint8Array.from(bin, (c) => c.charCodeAt(0))
    text = new TextDecoder("utf-8", { fatal: true }).decode(bytes)
  } catch {
    return null
  }
  text = text.trim()
  if (text === "" || text.length > max || /\s/.test(text)) return null
  return isWebUrl(text) ? text : null
}

/**
 * Take OSC 52 on `term` (xterm's parser): `onLink(url)` for an http(s) link
 * that passes osc52Link, nothing for anything else. The sequence is always
 * reported handled, so nothing else acts on it. Returns the disposable.
 */
export function registerOsc52(term, onLink) {
  return term.parser.registerOscHandler(52, (data) => {
    const url = osc52Link(data)
    if (url) onLink(url)
    return true
  })
}
