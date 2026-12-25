import { describe, it, expect } from "vitest"
import { keepFocus } from "../../js/hooks/keep_focus.js"

/** Task 01a29583: where the focus goes when a dialog's content changes by itself. */
describe("keepFocus", () => {
  const body = {}
  const elements = { back: { id: "back" }, form: { id: "form" } }
  const page = (activeElement) => ({
    body,
    activeElement,
    getElementById: (id) => elements[id] || null,
  })

  it("goes to the same button in the new content", () => {
    expect(keepFocus({ id: "back", isConnected: false }, "form", page(body))).toBe(elements.back)
  })

  it("goes to the new content when what had it is gone", () => {
    expect(keepFocus({ id: "retry", isConnected: false }, "form", page(body))).toBe(elements.form)
    expect(keepFocus({ id: "", isConnected: false }, "form", page(body))).toBe(elements.form)
  })

  it("leaves the focus alone where it is, or where it was nowhere", () => {
    expect(keepFocus({ id: "back", isConnected: false }, "form", page({}))).toBe(null)
    expect(keepFocus(null, "form", page(body))).toBe(null)
  })
})
