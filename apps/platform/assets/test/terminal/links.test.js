import { describe, it, expect } from "vitest"
import {
  URL_REGEX,
  ellipsizeStart,
  findLastUrl,
  hostLabel,
  isWebUrl,
  joinWrappedRows,
  linkSpans,
} from "../../js/terminal/links.js"
import { breakAt, fixtureRows, fixtureUri } from "./login_fixture.js"

const row = (text, isWrapped = false) => ({ text, isWrapped })

describe("joinWrappedRows rebuilds a link that wraps on a narrow screen", () => {
  it("rejoins a link wrapped across two rows", () => {
    const lines = joinWrappedRows([row("Open this: https://claude.ai/oauth/auth"), row("orize?code=abc123", true)])
    expect(lines).toEqual(["Open this: https://claude.ai/oauth/authorize?code=abc123"])
    expect(findLastUrl(lines)).toBe("https://claude.ai/oauth/authorize?code=abc123")
  })

  it("rejoins a link wrapped across three rows and keeps unwrapped rows apart", () => {
    const lines = joinWrappedRows([
      row("$ run"),
      row("https://example.com/a"),
      row("bcdef/ghij", true),
      row("kl?x=1", true),
      row("$ "),
    ])
    expect(lines).toEqual(["$ run", "https://example.com/abcdef/ghijkl?x=1", "$ "])
    expect(findLastUrl(lines)).toBe("https://example.com/abcdef/ghijkl?x=1")
  })

  it("treats a leading wrapped row as a line of its own", () => {
    expect(joinWrappedRows([row("tail", true), row("next")])).toEqual(["tail", "next"])
    expect(joinWrappedRows([])).toEqual([])
    expect(joinWrappedRows(undefined)).toEqual([])
  })
})

// A URL the CLI HARD-breaks: every row ends CR CR LF, so xterm's isWrapped is
// false and only the layout says the rows are one link (task 01a22883).
const LONG_URL =
  "https://claude.com/cai/oauth/authorize?code=true&client_id=" +
  "A".repeat(36) +
  "&response_type=code&redirect_uri=" +
  "A".repeat(59) +
  "&scope=" +
  "A".repeat(16) +
  "&code_challenge=" +
  "A".repeat(43) +
  "&code_challenge_method=S256&state=" +
  "A".repeat(43)

describe("joinWrappedRows(rows, cols) joins a URL the CLI hard-breaks at the terminal width", () => {
  it("(a) rejoins the captured 2-row sign-in URL (2.1.330, 40 and 48 cols)", () => {
    for (const [name, cols] of [["short40", 40], ["short48", 48]]) {
      const rows = fixtureRows(name)
      expect(rows.filter((r) => r.text.startsWith("https://"))).toHaveLength(1)
      expect(findLastUrl(joinWrappedRows(rows, cols))).toBe(fixtureUri(name))
    }
  })

  it("(a) rejoins the captured 9-row long form (2.1.300, 40 cols)", () => {
    const rows = fixtureRows("long40")
    expect(fixtureUri("long40").length).toBe(346)
    expect(findLastUrl(joinWrappedRows(rows, 40))).toBe(fixtureUri("long40"))
  })

  it("(a) rejoins a long URL hard-broken over 3+ rows at 44 cols", () => {
    const rows = [row("Use the URL below:"), ...breakAt(LONG_URL, 44), row(""), row("Paste code here if prompted >")]
    expect(rows.length).toBeGreaterThan(5)
    expect(findLastUrl(joinWrappedRows(rows, 44))).toBe(LONG_URL)
  })

  it("(a) rejoins a URL that starts mid-row behind a prompt", () => {
    const text = "go: " + LONG_URL
    expect(findLastUrl(joinWrappedRows(breakAt(text, 44), 44))).toBe(LONG_URL)
  })

  it("(a) rejoins a break that falls on a character a URL may not end on", () => {
    // Row 1 ends "...authorize?" at the last column: the regex alone stops before "?".
    const url = "https://claude.ai/oauth/authorize?" + "A".repeat(44)
    expect(url.indexOf("?")).toBe(33)
    expect(findLastUrl(joinWrappedRows(breakAt(url, 34), 34))).toBe(url)
  })

  it("(b) rejoins the same URL soft-wrapped (isWrapped), with or without cols", () => {
    expect(findLastUrl(joinWrappedRows(breakAt(LONG_URL, 44, { soft: true }), 44))).toBe(LONG_URL)
    expect(findLastUrl(joinWrappedRows(breakAt(LONG_URL, 44, { soft: true })))).toBe(LONG_URL)
  })

  it("(c) does not join the prompt that follows a URL ending at the row end", () => {
    const url = fixtureUri("short40").slice(0, 40)
    expect(url).toHaveLength(40)
    for (const next of ["Paste code here if prompted", " Paste code here if prompted", "Paste code here if prompted >"]) {
      const lines = joinWrappedRows([row(url), row(next)], 40)
      expect(lines).toEqual([url, next])
      expect(findLastUrl(lines)).toBe(url)
    }
  })

  it("(c) does not join a following row that starts a link of its own", () => {
    const url = "https://a.example/" + "A".repeat(22)
    expect(url).toHaveLength(40)
    expect(joinWrappedRows([row(url), row("https://b.example/x")], 40)).toEqual([url, "https://b.example/x"])
  })

  it("(d) leaves a short single-row URL unchanged", () => {
    const lines = joinWrappedRows([row("see https://a.example/x"), row("next")], 40)
    expect(lines).toEqual(["see https://a.example/x", "next"])
    expect(findLastUrl(lines)).toBe("https://a.example/x")
  })

  it("(d) does not join a row of plain words filled to cols onto a URL-looking row", () => {
    const words = "this row is plain words filled to forty."
    expect(words).toHaveLength(40)
    for (const next of ["https://a.example/x", "AAAA&state=AAAA", "example.com/path"]) {
      expect(joinWrappedRows([row(words), row(next)], 40)).toEqual([words, next])
    }
  })

  it("(d) does not join when the URL row is short of the last column", () => {
    const url = "https://a.example/" + "A".repeat(21)
    expect(url).toHaveLength(39)
    expect(joinWrappedRows([row(url), row("AAAA")], 40)).toEqual([url, "AAAA"])
  })

  it("without cols behaves exactly as before: hard-broken rows stay apart", () => {
    const rows = breakAt(LONG_URL, 44)
    expect(joinWrappedRows(rows)).toEqual(rows.map((r) => r.text))
    expect(findLastUrl(joinWrappedRows(rows))).toBe(LONG_URL.slice(0, 44))
  })
})

describe("findLastUrl", () => {
  it("returns the last of two links, across and within lines", () => {
    expect(findLastUrl(["https://first.example/a", "then https://second.example/b"])).toBe("https://second.example/b")
    expect(findLastUrl(["https://a.example/1 and http://b.example/2"])).toBe("http://b.example/2")
  })

  it("finds a link glued to a prefix", () => {
    expect(findLastUrl(["echo:https://x"])).toBe("https://x")
  })

  it("strips trailing punctuation and brackets", () => {
    for (const tail of [".", ",", ":", ";", "!", "?", ")"]) {
      expect(findLastUrl([`see https://example.com/path${tail}`])).toBe("https://example.com/path")
    }
    expect(findLastUrl(["(https://example.com/p)."])).toBe("https://example.com/p")
    expect(findLastUrl(['"https://example.com/q" next'])).toBe("https://example.com/q")
    expect(findLastUrl(["<https://example.com/r>"])).toBe("https://example.com/r")
  })

  it("never returns anything but http(s)", () => {
    expect(findLastUrl(["javascript:alert(1)"])).toBe(null)
    expect(findLastUrl(["data:text/html,<b>x</b>"])).toBe(null)
    expect(findLastUrl(["ftp://example.com/file file:///etc/passwd"])).toBe(null)
    expect(findLastUrl(["https://ok.example/a javascript:alert(1)"])).toBe("https://ok.example/a")
    expect(findLastUrl(["nothing here", ""])).toBe(null)
    expect(findLastUrl([])).toBe(null)
    expect(findLastUrl(undefined)).toBe(null)
  })

  it("uses the same pattern the island hands to the tap handler", () => {
    expect(URL_REGEX.test("https://a.example")).toBe(true)
    expect(isWebUrl("https://a.example")).toBe(true)
    expect(isWebUrl("javascript:alert(1)")).toBe(false)
    expect(isWebUrl("data:text/plain,hi")).toBe(false)
    expect(isWebUrl("not a url")).toBe(false)
    expect(isWebUrl(42)).toBe(false)
  })
})

describe("hostLabel names where a link really goes", () => {
  it("drops userinfo, so the host after @ is the one shown", () => {
    expect(hostLabel("https://claude.ai@evil.example/x")).toBe("evil.example")
  })

  it("returns a non-ASCII host in its xn-- form", () => {
    const host = hostLabel("https://exämple.com/a")
    expect(host).toMatch(/^xn--/)
    expect(host).toBe("xn--exmple-cua.com")
  })

  it("returns plain hosts lower-cased", () => {
    expect(hostLabel("HTTPS://Example.COM/A")).toBe("example.com")
  })

  it("returns null for garbage and non-web schemes", () => {
    expect(hostLabel("not a url")).toBe(null)
    expect(hostLabel("")).toBe(null)
    expect(hostLabel(null)).toBe(null)
    expect(hostLabel("javascript:alert(1)")).toBe(null)
    expect(hostLabel("https://")).toBe(null)
  })
})

describe("ellipsizeStart keeps the end of the host", () => {
  it("keeps the registrable end behind an ellipsis", () => {
    const out = ellipsizeStart("claude.ai.evil.example", 16)
    expect(out).toBe("…ai.evil.example")
    expect(out.length).toBe(16)
    expect(out.endsWith("evil.example")).toBe(true)
  })

  it("leaves a host that fits alone", () => {
    expect(ellipsizeStart("claude.ai", 16)).toBe("claude.ai")
    expect(ellipsizeStart("claude.ai", 9)).toBe("claude.ai")
  })

  it("is safe on bad input", () => {
    expect(ellipsizeStart(null, 10)).toBe("")
    expect(ellipsizeStart("abc", 0)).toBe("abc")
  })
})

describe("a hard break inside a quote block or before tmux padding (task 01a22883)", () => {
  const DOCS = "https://code.claude.com/docs/en/permission-modes"
  // The CLI at 47 cols: the link fills row 1 after a rule, row 2 starts with the gutter.
  const quoted = [row("──" + DOCS.slice(0, 45)), row("▎ " + DOCS.slice(45))]

  it("joins a continuation row behind a quote gutter", () => {
    expect(findLastUrl(joinWrappedRows(quoted, 47))).toBe(DOCS)
    expect(findLastUrl(joinWrappedRows([row("──" + DOCS.slice(0, 45)), row("│ " + DOCS.slice(45))], 47))).toBe(DOCS)
  })

  it("joins a last row tmux padded with real spaces, and a full row before it padded too", () => {
    const url = "https://a.example/" + "A".repeat(80)
    const rows = [row(url.slice(0, 47)), row(url.slice(47, 94)), row(url.slice(94).padEnd(47))]
    expect(findLastUrl(joinWrappedRows(rows, 47))).toBe(url)
  })

  it("does not join past a padded short row: the link ended there", () => {
    const url = "https://a.example/" + "A".repeat(20)
    expect(findLastUrl(joinWrappedRows([row(url.padEnd(47)), row("BBBB")], 47))).toBe(url)
  })

  it("a URL followed by a sentence never swallows the sentence, gutter or not", () => {
    const url = "https://a.example/" + "A".repeat(29)
    expect(url).toHaveLength(47)
    for (const next of ["▎ see the docs for more", "Press Enter to continue", "▎ Esc to cancel   ", "  ▎ two words"]) {
      const lines = joinWrappedRows([row(url), row(next)], 47)
      expect(lines, next).toEqual([url, next])
      expect(findLastUrl(lines)).toBe(url)
    }
  })

  it("a gutter row that starts a new link is its own link", () => {
    const url = "https://a.example/" + "A".repeat(29)
    expect(joinWrappedRows([row(url), row("▎ https://b.example/x")], 47)).toEqual([url, "▎ https://b.example/x"])
  })

  it("a tap's range on the gutter row starts after the gutter", () => {
    const [span] = linkSpans(quoted, 47)
    expect(span.url).toBe(DOCS)
    expect(span.from).toEqual({ row: 0, offset: 2 })
    expect(span.to).toEqual({ row: 1, offset: 2 + 3 })
  })
})
