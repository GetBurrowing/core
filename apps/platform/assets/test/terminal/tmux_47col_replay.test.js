// The real Claude CLI 2.1.300 behind tmux at 47 columns (the folded iPhone
// Duo's 382px web view), replayed byte for byte into @xterm/headless 6.0.0
// (task 01a22883 deploy fix). tmux strips OSC 8, so the rows are all there is:
//
//   * prompt screen: the docs link in the startup notice is hard-broken and
//     its second row starts with a quote gutter (`▎ `). Open used to offer a
//     45-char cut link, a 404.
//   * prompt -> picker: the same bytes, then the redraw that clears it. Open
//     used to keep offering the docs link after it left the screen.
//   * login: the 465-char sign-in URL over 10 rows; tmux padded the last row
//     with real spaces and Open used to take 423 of 465. Pressing c sends the
//     whole URL as OSC 52.
//
// Query values in the fixture are runs of A (test/fixtures/terminal_claude_login.md).
// Assertions name lengths and host+path only.

import { describe, it, expect } from "vitest"
import { readFileSync } from "node:fs"
import { resolve } from "node:path"
import { fileURLToPath } from "node:url"
import headless from "@xterm/headless"
import { lastUrl, visibleText } from "../../js/terminal/buffer_links.js"
import { createClipBar } from "../../js/terminal/clip_bar.js"
import { registerOsc52 } from "../../js/terminal/osc52.js"

const { Terminal } = headless
const FIXTURES = resolve(fileURLToPath(new URL(".", import.meta.url)), "../../../test/fixtures")
const bytes = (f) => readFileSync(resolve(FIXTURES, f))
const PROMPT = "terminal_claude_prompt_screen_47col_tmux.bin"
const PICKER = "terminal_claude_prompt_to_picker_47col_tmux.bin"
const LOGIN = "terminal_claude_login_47col_tmux_masked.bin"
const SHORT = "terminal_claude_login_47x19_tmux_masked.bin"
const DOCS = "https://code.claude.com/docs/en/permission-modes"

// The capture's pane: 47 x 28. Headless gates `buffer` and `parser` behind
// allowProposedApi; the browser build the island uses does not.
const newTerm = (rows = 28) => new Terminal({ cols: 47, rows, scrollback: 5000, allowProposedApi: true })
const write = (term, data) => new Promise((r) => term.write(data, r))
const where = (u) => {
  const x = new URL(u)
  return x.host + x.pathname
}

function el() {
  const classes = new Set()
  return {
    textContent: "",
    disabled: false,
    classList: { add: (c) => classes.add(c), remove: (c) => classes.delete(c), contains: (c) => classes.has(c) },
    setAttribute() {},
    removeAttribute() {},
  }
}

function barOn(term) {
  const els = { text: el(), host: el(), icon: el(), paste: el(), open: el(), copy: el(), screen: el(), full: el() }
  const opened = []
  const bar = createClipBar(els, {
    clipboard: { readText: async () => "" },
    copy: async () => true,
    term: { lastUrl: () => lastUrl(term), visibleText: () => visibleText(term) },
    guardedPaste: async () => false,
    openLink: (_e, u) => opened.push(u),
    schedule: () => () => {},
  })
  bar.setConnected(true)
  return { bar, els, opened }
}

describe("47 cols behind tmux: Open takes the whole link the CLI printed", () => {
  it("prompt screen: the docs link behind the quote gutter, all 48 chars, not the 45-char cut", async () => {
    const term = newTerm()
    await write(term, bytes(PROMPT))
    const url = lastUrl(term)
    expect(url && url.length).toBe(48)
    expect(url).toBe(DOCS)
  })

  it("prompt -> picker: the docs link is offered, then cleared when the redraw removes it", async () => {
    const term = newTerm()
    const { bar, els, opened } = barOn(term)
    const all = bytes(PICKER)
    const prompt = bytes(PROMPT)
    expect(all.subarray(0, prompt.length).equals(prompt)).toBe(true)
    await write(term, prompt)
    bar.refreshLink()
    expect(bar.link).toBe(DOCS)
    await write(term, all.subarray(prompt.length))
    expect(lastUrl(term)).toBe(null)
    bar.refreshLink()
    expect(bar.link).toBe(null)
    expect(els.open.disabled).toBe(true)
    bar.open()
    expect(opened).toEqual([])
  })

  it("login: the sign-in URL with its tmux-padded last row, 465 of 465", async () => {
    const term = newTerm()
    await write(term, bytes(LOGIN))
    const url = lastUrl(term)
    expect(url && url.length).toBe(465)
    expect(where(url)).toBe("claude.com/cai/oauth/authorize")
    const params = [...new URL(url).searchParams]
    expect(params.map(([k]) => k)).toEqual([
      "code",
      "client_id",
      "response_type",
      "redirect_uri",
      "scope",
      "code_challenge",
      "code_challenge_method",
      "state",
    ])
    for (const [k, v] of params) expect(/^A+$/.test(v), k).toBe(true)
  })

  it("login, c pressed: OSC 52 hands the clip bar the same 465-char URL", async () => {
    const term = newTerm()
    const { bar, els } = barOn(term)
    const got = []
    registerOsc52(term, (u) => {
      got.push(u)
      bar.programCopied(u)
    })
    await write(term, bytes(LOGIN))
    expect(got).toHaveLength(1)
    expect(got[0].length).toBe(465)
    expect(got[0]).toBe(lastUrl(term))
    bar.refreshLink()
    expect(bar.link).toBe(got[0])
    expect(els.full.classList.contains("terminal-clip-off")).toBe(false)
  })

  it("login on a 19-row screen (the live 382x678 view), c pressed: the URL's head is above the top, OSC 52 still gives Open all 465", async () => {
    const term = newTerm(19)
    const { bar, els, opened } = barOn(term)
    registerOsc52(term, (u) => bar.programCopied(u))
    await write(term, bytes(SHORT))
    // What the rows alone give: no link (its first two rows are not in the buffer).
    expect(lastUrl(term)).toBe(null)
    bar.refreshLink()
    expect(bar.link && bar.link.length).toBe(465)
    expect(where(bar.link)).toBe("claude.com/cai/oauth/authorize")
    expect(els.full.classList.contains("terminal-clip-off")).toBe(false)
    bar.open()
    expect(opened.map((u) => u.length)).toEqual([465])
    // The CLI moves on (screen cleared): the link goes with it.
    await write(term, "\x1b[H\x1b[2J> ")
    bar.refreshLink()
    expect(bar.link).toBe(null)
    expect(els.open.disabled).toBe(true)
  })
})
