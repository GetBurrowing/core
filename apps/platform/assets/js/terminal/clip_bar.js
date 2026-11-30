// The phone clipboard bar and its host line (task 01a225af stage 2).
//
// Paste puts the clipboard into the terminal, Open and Copy act on the last
// link the terminal printed, and Copy screen takes the visible rows. A link
// the program itself hands the clipboard (OSC 52, the CLI's "c to copy",
// task 01a22883) becomes the current link, but only while the screen shows
// it (a run of SHOWN_PART_CHARS or more of it on a visible row): it is the one
// source the column width never cuts, and a link the user cannot see is
// never taken. It goes to the native clipboard when the app has one
// (deps.nativeCopy); otherwise the line offers "Copy full link", because a
// browser only lets a tap write the clipboard. The line
// above the bar says where that link goes: the parsed host only, never the
// link itself, a code or anything read from the clipboard.
//
// Everything outside is injected (the elements, the clipboard, the terminal,
// the paste guard, the opener, the timer), so this runs in node tests. The
// link is held in memory only, one at a time, and dropped when the session
// ends. Nothing here logs, stores or sends anything; a failed clipboard read
// is swallowed and shown as a message.

import { ellipsizeStart, hostLabel, isWebUrl } from "./links.js"

export const MESSAGES = Object.freeze({
  idle: "No link yet",
  linkTo: "Link to",
  linkCopied: "Link copied",
  screenCopied: "Screen copied",
  pasted: "Pasted",
  nothing: "Nothing to paste",
  blocked: "Paste blocked. Try Paste again.",
  copyFailed: "Couldn't copy",
  ended: "Session ended. Link forgotten.",
  fullCopied: "Full link copied",
  copyFull: "Copy full link",
})

// The ones that wear the success tick (canvas: "✓ Link copied").
const TICKED = new Set(["linkCopied", "screenCopied", "pasted", "fullCopied"])

export const FLASH_MS = 3000

// A row this long that is part of the copied link means the screen still
// shows it (a URL's last row on the CLI is often shorter than the width, so
// this is well under a row; a coincidental match this long is not plausible).
export const SHOWN_PART_CHARS = 16
const GUTTER = /^ *[\u2500-\u259F] /

// Host budget in mono characters next to "Link to" (canvas: about 40 at 390px,
// about 31 at 320px).
export const hostBudget = (width) => (width < 360 ? 31 : 40)

/**
 * `els`: { text, host, icon, paste, open, copy, screen, full? } (the line's
 * three children, the four buttons, and the line's "Copy full link"
 * button, which the island adds). `deps`: { clipboard, copy(text) -> Promise<bool>,
 * term: { visibleText(), lastUrl() }, guardedPaste(text) -> Promise<bool>,
 * openLink(event, url), schedule(fn, ms) -> cancel, budget() -> number,
 * nativeCopy?(text) -> Promise<bool> (null or absent off the native app) }.
 */
export function createClipBar(els, deps) {
  const schedule = deps.schedule ?? ((fn, ms) => {
    const t = setTimeout(fn, ms)
    return () => clearTimeout(t)
  })
  const budget = deps.budget ?? (() => 40)

  let link = null
  // The link the program handed the clipboard (OSC 52), while it is current.
  let pinned = null
  // Show "Copy full link": the pinned link did not reach a native clipboard.
  let offerFull = false
  let mode = "ro"
  let connected = false
  let everConnected = false
  let flash = null
  let cancelFlash = () => {}

  const host = () => (link ? hostLabel(link) : null)

  const render = () => {
    const h = host()
    let text
    let shownHost = ""
    let idle = false
    let tick = false
    if (flash) {
      text = MESSAGES[flash]
      tick = TICKED.has(flash)
    } else if (!connected && everConnected) {
      text = MESSAGES.ended
    } else if (h) {
      text = MESSAGES.linkTo
      shownHost = ellipsizeStart(h, budget())
    } else {
      text = MESSAGES.idle
      idle = true
    }
    els.text.textContent = text
    els.host.textContent = shownHost
    toggle(els.host, "terminal-clip-off", shownHost === "")
    toggle(els.icon, "terminal-clip-off", !tick)
    toggle(els.text, "terminal-clip-idle", idle)

    setDisabled(els.paste, !(connected && mode === "rw"))
    setDisabled(els.open, !(connected && h))
    setDisabled(els.copy, !(connected && h))
    setDisabled(els.screen, !connected)
    els.open.setAttribute("aria-label", h ? `Open link to ${h}` : "Open link")
    els.copy.setAttribute("aria-label", h ? `Copy link to ${h}` : "Copy link")
    if (els.full) toggle(els.full, "terminal-clip-off", !(connected && pinned && offerFull))
  }

  // The screen still shows part of `url`: a row (quote gutter aside) of at
  // least SHOWN_PART_CHARS that is a piece of it. On a short screen the CLI's
  // URL starts above the top row, so lastUrl finds no link while the rest of
  // it is still there.
  const showsPart = (url) => {
    let text = ""
    try {
      text = deps.term.visibleText() ?? ""
    } catch {
      return false
    }
    return text.split("\n").some((row) => {
      const piece = row.replace(GUTTER, "").trim()
      return piece.length >= SHOWN_PART_CHARS && url.includes(piece)
    })
  }

  const forget = () => {
    link = null
    pinned = null
    offerFull = false
  }

  const show = (key) => {
    cancelFlash()
    flash = key
    render()
    cancelFlash = schedule(() => {
      flash = null
      cancelFlash = () => {}
      render()
    }, FLASH_MS)
  }

  const clearFlash = () => {
    cancelFlash()
    cancelFlash = () => {}
    flash = null
  }

  const api = {
    get link() {
      return link
    },

    setMode(next) {
      mode = next === "rw" ? "rw" : "ro"
      render()
    },

    setConnected(on) {
      connected = Boolean(on)
      if (connected) everConnected = true
      else {
        forget()
        clearFlash()
      }
      render()
    },

    /**
     * Re-read the last link from the terminal. A newer link replaces the old
     * one, and no link on screen clears it: a link that has left the screen
     * (the program redrew) is not offered. The link the program copied stays
     * while the screen still shows it: whole, cut at the width, or with its
     * first rows above the top of a short screen.
     */
    refreshLink() {
      if (!connected) return
      const found = deps.term.lastUrl()
      const next = found && isWebUrl(found) ? found : null
      if (pinned && ((next && pinned.startsWith(next)) || showsPart(pinned))) return
      if (!pinned && next === link) return
      forget()
      link = next
      render()
    },

    /**
     * The program put `url` on the clipboard (OSC 52; the island has already
     * decoded it and kept only an http(s) link under the size cap). If the
     * screen shows it (a run of SHOWN_PART_CHARS or more of it on a visible
     * row) it becomes the current link, and goes to the native clipboard when
     * there is one. Without one (Safari, or an app build older than copyText)
     * the line offers "Copy full link" for a tap. A link the screen does not
     * show is refused outright: no state, no clipboard, no button.
     */
    async programCopied(url) {
      if (!(connected && isWebUrl(url))) return
      if (!showsPart(url)) return
      link = url
      pinned = url
      offerFull = false
      render()
      const ok = deps.nativeCopy ? await tryCopy(deps.nativeCopy, url) : false
      if (pinned !== url) return
      if (ok) show("fullCopied")
      else {
        offerFull = true
        render()
      }
    },

    /** The "Copy full link" tap: the copied link through the page clipboard. */
    async copyFull() {
      if (!(connected && pinned)) return
      const ok = await tryCopy(deps.copy, pinned)
      if (ok) offerFull = false
      show(ok ? "fullCopied" : "copyFailed")
    },

    async paste() {
      if (!(connected && mode === "rw")) return
      let text
      try {
        text = await deps.clipboard.readText()
      } catch {
        return show("blocked")
      }
      if (typeof text !== "string" || text === "") return show("nothing")
      let pasted = false
      try {
        pasted = await deps.guardedPaste(text)
      } catch {
        pasted = false
      }
      if (pasted) show("pasted")
    },

    open(event = null) {
      if (!(connected && link)) return false
      return deps.openLink(event, link)
    },

    async copyLink() {
      if (!(connected && link)) return
      const ok = await tryCopy(deps.copy, link)
      show(ok ? "linkCopied" : "copyFailed")
    },

    async copyScreen() {
      if (!connected) return
      const ok = await tryCopy(deps.copy, deps.term.visibleText())
      show(ok ? "screenCopied" : "copyFailed")
    },

    /** Route a tap on `[data-terminal-clip=<kind>]`. */
    handle(kind, event = null) {
      if (kind === "paste") return api.paste()
      if (kind === "open") return api.open(event)
      if (kind === "copy") return api.copyLink()
      if (kind === "screen") return api.copyScreen()
      if (kind === "full") return api.copyFull()
    },

    render,

    destroy() {
      clearFlash()
      forget()
    },
  }

  render()
  return api
}

async function tryCopy(copy, text) {
  try {
    return Boolean(await copy(text))
  } catch {
    return false
  }
}

function setDisabled(el, off) {
  el.disabled = off
  if (off) el.setAttribute("disabled", "")
  else el.removeAttribute("disabled")
}

function toggle(el, cls, on) {
  if (on) el.classList.add(cls)
  else el.classList.remove(cls)
}
