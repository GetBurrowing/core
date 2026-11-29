import { describe, it, expect } from "vitest"
import {
  URL_REGEX,
  ellipsizeStart,
  findLastUrl,
  hostLabel,
  isWebUrl,
  joinWrappedRows,
} from "../../js/terminal/links.js"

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
