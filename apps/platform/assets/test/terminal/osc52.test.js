// OSC 52 (task 01a22883): the Claude CLI's "c to copy" puts the whole sign-in
// URL on the clipboard this way. Only an http(s) link under the cap is taken.

import { describe, it, expect } from "vitest"
import { OSC52_MAX, osc52Link, registerOsc52 } from "../../js/terminal/osc52.js"

const b64 = (s) => Buffer.from(s, "utf8").toString("base64")
const URL_465 = "https://claude.com/cai/oauth/authorize?code=true&state=" + "A".repeat(465 - 55)

describe("osc52Link", () => {
  it("decodes the payload tmux passes (empty selection) and the c selection", () => {
    expect(URL_465).toHaveLength(465)
    expect(osc52Link(";" + b64(URL_465))).toBe(URL_465)
    expect(osc52Link("c;" + b64(URL_465))).toBe(URL_465)
    expect(osc52Link("c;" + b64("http://example.org/x"))).toBe("http://example.org/x")
  })

  it("takes only http(s)", () => {
    for (const s of ["javascript:alert(1)", "file:///etc/hosts", "ftp://example.org/x", "data:text/html,hi", "mailto:a@b.c"]) {
      expect(osc52Link(";" + b64(s)), s).toBe(null)
    }
  })

  it("refuses text that is not one URL", () => {
    for (const s of ["hello world", "sk-ant-not-a-url", "https://a.example/x and more", "", "   "]) {
      expect(osc52Link(";" + b64(s)), JSON.stringify(s)).toBe(null)
    }
  })

  it("refuses a link over the size cap, and takes one at it", () => {
    const at = "https://a.example/" + "A".repeat(OSC52_MAX - 18)
    expect(at).toHaveLength(OSC52_MAX)
    expect(osc52Link(";" + b64(at))).toBe(at)
    expect(osc52Link(";" + b64(at + "A"))).toBe(null)
    expect(osc52Link(";" + "QUFB".repeat(100000))).toBe(null)
  })

  it("refuses a clipboard query, bad base64, bad UTF-8 and a missing selection", () => {
    expect(osc52Link(";?")).toBe(null)
    expect(osc52Link("c;?")).toBe(null)
    expect(osc52Link(";not base64!")).toBe(null)
    expect(osc52Link(";" + Buffer.from([0x68, 0x74, 0xff, 0xfe]).toString("base64"))).toBe(null)
    expect(osc52Link(b64(URL_465))).toBe(null)
    expect(osc52Link(null)).toBe(null)
  })
})

describe("registerOsc52", () => {
  it("hands a link to onLink, nothing else, and always reports the sequence handled", () => {
    let handler
    const term = { parser: { registerOscHandler: (id, fn) => ((handler = { id, fn }), { dispose() {} }) } }
    const got = []
    registerOsc52(term, (u) => got.push(u))
    expect(handler.id).toBe(52)
    expect(handler.fn(";" + b64(URL_465))).toBe(true)
    expect(handler.fn(";" + b64("not a url"))).toBe(true)
    expect(handler.fn(";?")).toBe(true)
    expect(got).toEqual([URL_465])
  })
})
