// Remote terminal island: a SEPARATE esbuild entry point (the `terminal`
// profile in config/config.exs), never part of js/app.js. xterm.js is large and
// only the terminal page needs it. test/no_xterm_in_app_bundle_test.mjs asserts
// on the built app.js bytes.
//
// Loaded on demand by js/lib/load_terminal.js, which resolves with
// `window.__burrow_terminal`: `{ mount, openLink }`.
//
// This file wires the pieces: xterm, the fit and web links addons, a Phoenix
// socket to /terminal/ws, and TerminalSession (js/terminal/session.js). It does
// not touch what the terminal prints: output goes to xterm unmodified. Links are
// recognised here in the browser, from the rendered buffer xterm keeps
// (js/terminal/links.js), never from the byte stream.

import { Terminal } from "@xterm/xterm"
import { FitAddon } from "@xterm/addon-fit"
import { WebLinksAddon } from "@xterm/addon-web-links"
import "@xterm/xterm/css/xterm.css"
import { Socket } from "phoenix"
import { supportsX25519 } from "./terminal/crypto.js"
import { THEME } from "./terminal/palette.js"
import { TerminalSession, toArrayBuffer } from "./terminal/session.js"
import { KEY_BYTES, applyCtrl, holdFocus } from "./terminal/keys.js"
import { needsConfirm, confirmText } from "./terminal/paste.js"
import { URL_REGEX, findLastUrl, isWebUrl, joinWrappedRows } from "./terminal/links.js"
import { createClipBar, hostBudget } from "./terminal/clip_bar.js"
import { copyText } from "./hooks/copy_to_clipboard.js"

// How far back the last link is looked for: the screen plus this many rows.
const LINK_SCROLLBACK_ROWS = 200

/** Rows `from` .. `to` (exclusive) of xterm's active buffer, as links.js reads them. */
function bufferRows(term, from, to) {
  const buffer = term.buffer.active
  const rows = []
  for (let i = Math.max(0, from); i < Math.min(to, buffer.length); i++) {
    const line = buffer.getLine(i)
    if (line) rows.push({ text: line.translateToString(true), isWrapped: line.isWrapped })
  }
  return rows
}

/** The text on screen now: wrapped rows rejoined, trailing blank rows dropped. */
function visibleText(term) {
  if (!term) return ""
  const top = term.buffer.active.viewportY
  const lines = joinWrappedRows(bufferRows(term, top, top + term.rows))
  while (lines.length && lines[lines.length - 1].trim() === "") lines.pop()
  return lines.join("\n")
}

/** The last http(s) link in the bottom screen and the rows just above it. */
function lastUrl(term) {
  if (!term) return null
  const base = term.buffer.active.baseY
  return findLastUrl(joinWrappedRows(bufferRows(term, base - LINK_SCROLLBACK_ROWS, base + term.rows)))
}

const FONT = '"JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace'

/**
 * Open a link from the terminal in a new tab. Only http(s); anything else is
 * ignored. Shared by a tap on a link in the terminal and the Open button, and
 * silent on purpose: the link is never logged.
 */
export function openLink(_event, uri) {
  if (!isWebUrl(uri)) return false
  window.open(uri, "_blank", "noopener,noreferrer")
  return true
}

/** A Phoenix channel as the session's adapter. One socket per attempt, so a token is never reused. */
function phoenixConnect(runtimeId, token) {
  const socket = new Socket("/terminal/ws", { params: { token }, reconnectAfterMs: () => 1e9 })
  socket.connect()
  const channel = socket.channel("terminal_view:" + runtimeId, {})
  let closeCb = () => {}
  channel.onClose(() => closeCb())
  channel.onError(() => closeCb())
  socket.onError(() => closeCb())
  return {
    on: (event, cb) => channel.on(event, cb),
    onClose: (cb) => (closeCb = cb),
    join: () =>
      new Promise((resolve, reject) => {
        channel
          .join()
          .receive("ok", resolve)
          .receive("error", (e) => reject(e ?? {}))
          .receive("timeout", () => reject({ reason: "timeout" }))
      }),
    push: (event, payload) =>
      new Promise((resolve, reject) => {
        channel.push(event, toArrayBuffer(payload)).receive("ok", resolve).receive("error", reject).receive("timeout", reject)
        // `in`, `hello`, `resize` and `detach` carry no reply; do not wait.
        if (event !== "mode") resolve()
      }),
    leave: () => {
      channel.leave()
      socket.disconnect()
    },
  }
}

function confirmPaste(host, text) {
  return new Promise((resolve) => {
    const dialog = document.createElement("dialog")
    dialog.className = "rounded-xl border border-edge bg-base-100 p-5 text-base-content backdrop:bg-black/50"
    const msg = document.createElement("p")
    msg.className = "text-sm"
    msg.textContent = confirmText(text)
    const row = document.createElement("div")
    row.className = "mt-4 flex justify-end gap-2"
    const cancel = document.createElement("button")
    cancel.type = "button"
    cancel.textContent = "Cancel"
    cancel.className = "rounded-md border border-edge px-3 py-1.5 text-sm text-base-content"
    const ok = document.createElement("button")
    ok.type = "button"
    ok.textContent = "Paste"
    ok.className = "rounded-md bg-primary px-3 py-1.5 text-sm text-primary-content"
    const done = (value) => {
      dialog.close()
      dialog.remove()
      resolve(value)
    }
    cancel.addEventListener("click", () => done(false))
    ok.addEventListener("click", () => done(true))
    dialog.addEventListener("cancel", (e) => {
      e.preventDefault()
      done(false)
    })
    row.append(cancel, ok)
    dialog.append(msg, row)
    host.append(dialog)
    dialog.showModal()
    ok.focus()
  })
}

/**
 * Mount the terminal. `ctx`: { root, host, runtimeId, pushEvent(event, payload, cb), handleEvent(event, cb) }.
 * Returns { destroy }.
 */
async function mount(ctx) {
  const { root, host, runtimeId } = ctx
  const state = (s, reason) => ctx.pushEvent("terminal_state", { state: s, reason })

  if (!(await supportsX25519())) {
    // Never fall back to plaintext.
    state("unsupported")
    return { destroy() {} }
  }

  const phone = window.matchMedia("(max-width: 1023px)")
  const enc = new TextEncoder()
  let term = null
  let fit = null
  let ctrl = false
  let observer = null
  let linkTimer = null
  let bar = null
  // The key row and the clipboard bar render beside the hook element, not in
  // it, so their taps are heard on the page's terminal screen.
  const screen = root.closest?.("#terminal-screen") ?? root

  // xterm is created only once a session has really connected, so a refused
  // join (someone else's terminal, the opt-in off) never builds a terminal.
  const openTerm = () => {
    if (term) return
    term = new Terminal({
      theme: THEME,
      fontFamily: FONT,
      fontSize: phone.matches ? 13 : 14,
      lineHeight: 1.2,
      letterSpacing: 0,
      cursorStyle: "block",
      cursorBlink: false,
      allowProposedApi: false,
      disableStdin: true,
      scrollback: 5000,
    })
    fit = new FitAddon()
    term.loadAddon(fit)
    term.loadAddon(new WebLinksAddon(openLink, { urlRegex: URL_REGEX }))
    term.open(host)
    term.onData((text) => sendText(text))
    term.onWriteParsed(() => {
      clearTimeout(linkTimer)
      linkTimer = setTimeout(() => bar?.refreshLink(), 120)
    })
    term.onResize(({ cols, rows }) => session.resize(cols, rows))
    observer = new ResizeObserver(refit)
    observer.observe(host)
    refit()
    session.resize(term.cols, term.rows)
  }

  const refit = () => {
    try {
      fit?.fit()
    } catch {
      /* hidden or zero-sized */
    }
  }

  const session = new TerminalSession({
    getToken: () =>
      new Promise((resolve) => ctx.pushEvent("terminal_token", {}, (reply) => resolve(reply?.token ?? null))),
    connect: (token) => phoenixConnect(runtimeId, token),
    term: {
      // The session sees only these three. There is deliberately no clear or reset.
      write: (bytes) => {
        openTerm()
        term.write(bytes)
      },
      setInputEnabled: (on) => {
        if (term) term.options.disableStdin = !on
      },
      setDimmed: (dim) => host.setAttribute("data-dimmed", String(dim)),
    },
    onState: (s, reason) => {
      if (s === "connected") openTerm()
      bar?.setConnected(s === "connected")
      if (s === "connected") bar?.refreshLink()
      state(s, reason)
    },
    onCwd: (cwd) => ctx.pushEvent("terminal_cwd", { cwd }),
    onMode: (mode) => {
      bar?.setMode(mode)
      ctx.pushEvent("terminal_mode", { mode })
    },
  })

  const sendText = (text) => session.send(enc.encode(ctrl ? applyCtrl(text) : text)).then(() => (ctrl = false))

  // The one paste path, for the native paste event and the Paste button alike:
  // more than one line asks first (terminal/paste.js), then the text goes in
  // as typed input through term.paste -> onData -> sendText. Resolves true
  // when it was pasted.
  const guardedPaste = async (text) => {
    if (!term || session.mode !== "rw" || typeof text !== "string" || text === "") return false
    if (needsConfirm(text) && !(await confirmPaste(root, text))) return false
    term.paste(text)
    return true
  }

  const onPaste = (e) => {
    const text = e.clipboardData?.getData("text") ?? ""
    if (term && session.mode === "rw" && needsConfirm(text)) {
      e.preventDefault()
      e.stopPropagation()
      guardedPaste(text)
    }
  }
  host.addEventListener("paste", onPaste, true)

  // Phone clipboard bar (rendered by the LiveView for the owner, both modes).
  const lineEl = screen.querySelector?.("#terminal-link-line")
  const barEl = screen.querySelector?.("#terminal-clip-bar")
  const clip = (kind) => barEl?.querySelector(`[data-terminal-clip="${kind}"]`)
  bar =
    lineEl && barEl
      ? createClipBar(
          {
            text: lineEl.querySelector("[data-clip-text]"),
            host: lineEl.querySelector("[data-clip-host]"),
            icon: lineEl.querySelector("[data-clip-icon]"),
            paste: clip("paste"),
            open: clip("open"),
            copy: clip("copy"),
            screen: clip("screen"),
          },
          {
            clipboard: {
              readText: () => navigator.clipboard.readText(),
            },
            copy: (text) => copyText(text),
            term: { visibleText: () => visibleText(term), lastUrl: () => lastUrl(term) },
            guardedPaste,
            openLink,
            budget: () => hostBudget(window.innerWidth),
          },
        )
      : null

  const onClip = (e) => {
    const btn = e.target.closest?.("[data-terminal-clip]")
    if (!btn || !bar || btn.disabled) return
    bar.handle(btn.getAttribute("data-terminal-clip"), e)
    term?.focus()
  }

  // Phone key row (rendered by the LiveView in Can type only).
  const onKey = (e) => {
    const btn = e.target.closest?.("[data-terminal-key]")
    if (!btn) return
    const key = btn.getAttribute("data-terminal-key")
    if (key === "ctrl") {
      ctrl = !ctrl
      btn.setAttribute("aria-pressed", String(ctrl))
    } else if (KEY_BYTES[key]) {
      session.send(enc.encode(KEY_BYTES[key]))
    }
    term?.focus()
  }
  screen.addEventListener("click", onKey)
  screen.addEventListener("click", onClip)
  screen.addEventListener("pointerdown", holdFocus)
  screen.addEventListener("mousedown", holdFocus)

  ctx.handleEvent("terminal:set_mode", async ({ mode }) => {
    const ok = await session.setMode(mode)
    if (ok && mode === "rw") term?.focus()
  })

  session.start()

  return {
    destroy() {
      observer?.disconnect()
      host.removeEventListener("paste", onPaste, true)
      screen.removeEventListener("click", onKey)
      screen.removeEventListener("click", onClip)
      screen.removeEventListener("pointerdown", holdFocus)
      screen.removeEventListener("mousedown", holdFocus)
      clearTimeout(linkTimer)
      bar?.destroy()
      session.detach()
      term?.dispose()
    },
  }
}

const api = Object.freeze({ mount, openLink })
window.__burrow_terminal = api
export default api
