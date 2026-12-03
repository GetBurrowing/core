import { describe, it, expect } from "vitest"
import { confirmText, countLines, needsConfirm } from "../../js/terminal/paste.js"
import { KEY_BYTES, applyCtrl, holdFocus } from "../../js/terminal/keys.js"

describe("paste confirm counts lines in the user's clipboard", () => {
  it("counts lines, treating a trailing break as an ending", () => {
    expect(countLines("")).toBe(0)
    expect(countLines("ls")).toBe(1)
    expect(countLines("ls\n")).toBe(1)
    expect(countLines("a\nb")).toBe(2)
    expect(countLines("a\r\nb\r\nc\r\n")).toBe(3)
    expect(countLines("a\rb")).toBe(2)
    expect(countLines("a\n\nb")).toBe(3)
  })

  it("asks only for more than one line, with the count in the text", () => {
    expect(needsConfirm("ls")).toBe(false)
    expect(needsConfirm("ls\n")).toBe(false)
    expect(needsConfirm("a\nb")).toBe(true)
    expect(confirmText("a\nb\nc")).toBe("Paste 3 lines into your terminal?")
  })
})

describe("phone key row", () => {
  it("maps Esc, Tab and the arrows", () => {
    expect(KEY_BYTES.esc).toBe("\x1b")
    expect(KEY_BYTES.tab).toBe("\t")
    expect(KEY_BYTES.up).toBe("\x1b[A")
    expect(KEY_BYTES.down).toBe("\x1b[B")
    expect(KEY_BYTES.right).toBe("\x1b[C")
    expect(KEY_BYTES.left).toBe("\x1b[D")
  })

  it("Ctrl turns the next character into its control code", () => {
    expect(applyCtrl("c")).toBe("\x03")
    expect(applyCtrl("C")).toBe("\x03")
    expect(applyCtrl("d")).toBe("\x04")
    expect(applyCtrl("1")).toBe("1")
    expect(applyCtrl("ab")).toBe("ab")
  })

  it("pressing a key button keeps focus in the terminal; other presses are untouched", () => {
    const press = (target) => {
      const e = { target, prevented: false, preventDefault() { this.prevented = true } }
      holdFocus(e)
      return e.prevented
    }
    // A stub that answers closest() like the DOM does for a selector list.
    const inside = (attr) => ({ closest: (sel) => (sel.split(",").map((x) => x.trim()).includes(attr) ? {} : null) })
    const inKey = inside("[data-terminal-key]")
    const inClip = inside("[data-terminal-clip]")
    const outside = { closest: () => null }
    expect(press(inKey)).toBe(true)
    expect(press(inClip)).toBe(true)
    expect(press(inside("[data-other]"))).toBe(false)
    expect(press(outside)).toBe(false)
    expect(press({})).toBe(false)
    expect(press(null)).toBe(false)
  })

  it("Ctrl then b sends the tmux prefix byte", () => {
    expect(applyCtrl("b")).toBe("\x02")
  })
})
