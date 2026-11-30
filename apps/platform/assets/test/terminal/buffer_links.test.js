import { describe, it, expect } from "vitest"
import { createLinkProvider, lastUrl, visibleText } from "../../js/terminal/buffer_links.js"
import { breakAt, fakeTerm, fixtureRows, fixtureUri } from "./login_fixture.js"

const provide = (term, y) => {
  let got = "not called"
  createLinkProvider(term, () => {}).provideLinks(y, (links) => (got = links))
  return got
}

describe("lastUrl reads the whole link the CLI broke across rows", () => {
  for (const name of ["short40", "short48", "long40"]) {
    it(`${name}: Open and Copy take the full URI`, () => {
      const rows = fixtureRows(name)
      const cols = name.endsWith("48") ? 48 : 40
      expect(lastUrl(fakeTerm(rows, cols))).toBe(fixtureUri(name))
    })
  }

  it("is null without a terminal, and copy-screen text keeps the rows as printed", () => {
    expect(lastUrl(null)).toBe(null)
    const rows = fixtureRows("short40")
    const text = visibleText(fakeTerm(rows, 40))
    expect(text.split("\n")).toContain(rows.find((r) => r.text.startsWith("https://")).text)
  })
})

describe("createLinkProvider makes every row of a broken link tap the whole link", () => {
  it("long form: each of the 9 rows yields one link with the full URI and the full range", () => {
    const rows = [{ text: "$", isWrapped: false }, ...fixtureRows("long40")]
    const term = fakeTerm(rows, 40)
    const first = rows.findIndex((r) => r.text.startsWith("https://"))
    const uri = fixtureUri("long40")
    const last = first + Math.ceil(uri.length / 40) - 1
    for (let i = first; i <= last; i++) {
      const links = provide(term, i + 1)
      expect(links).toHaveLength(1)
      expect(links[0].text).toBe(uri)
      expect(links[0].range).toEqual({ start: { x: 1, y: first + 1 }, end: { x: uri.length % 40, y: last + 1 } })
    }
    expect(provide(term, first)).toBe(undefined)
    expect(provide(term, last + 2)).toBe(undefined)
  })

  it("a link behind a prompt starts at its own column, and a tap opens the full URL through open", () => {
    const url = "https://claude.ai/oauth/authorize?" + "A".repeat(60)
    const term = fakeTerm(breakAt("go: " + url, 44), 44)
    const opened = []
    let links
    createLinkProvider(term, (event, u) => opened.push([event, u])).provideLinks(2, (l) => (links = l))
    expect(links[0].range.start).toEqual({ x: 5, y: 1 })
    links[0].activate("tap", links[0].text)
    expect(opened).toEqual([["tap", url]])
  })

  it("a prompt after the link is not part of it", () => {
    const url = "https://a.example/" + "A".repeat(22)
    const term = fakeTerm(
      [
        { text: url, isWrapped: false },
        { text: "Paste code here if prompted", isWrapped: false },
      ],
      40,
    )
    expect(provide(term, 1)[0].text).toBe(url)
    expect(provide(term, 2)).toBe(undefined)
  })
})
