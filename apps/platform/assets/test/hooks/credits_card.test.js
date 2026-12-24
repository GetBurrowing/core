import { describe, it, expect } from "vitest"
import { focusAfter } from "../../js/hooks/credits_card.js"
import { storeApp } from "../../js/lib/store_app.js"

/** Task 01a29583 stage 4: where the focus goes, and what counts as a phone app. */
describe("focusAfter", () => {
  const body = {}
  const heading = {}
  const page = (activeElement) => ({
    body,
    activeElement,
    getElementById: (id) => (id === "panel" ? heading : null),
  })

  it("leaves the focus alone where the card never had it, or where it is now", () => {
    expect(focusAfter(null, "card panel", page(body))).toBe(null)
    expect(focusAfter({ isConnected: false }, "card panel", page({}))).toBe(null)
  })

  it("gives it back to an element that only moved", () => {
    const button = { isConnected: true }
    expect(focusAfter(button, "card panel", page(body))).toBe(button)
  })

  it("goes to the first heading on the page when the element went away", () => {
    expect(focusAfter({ isConnected: false }, "card panel", page(body))).toBe(heading)
    expect(focusAfter({ isConnected: false }, "card", page(body))).toBe(null)
  })
})

describe("storeApp", () => {
  it("is true only inside a Capacitor shell", () => {
    expect(storeApp({ Capacitor: { isNativePlatform: () => true } })).toBe(true)
    expect(storeApp({ Capacitor: { isNativePlatform: () => false } })).toBe(false)
    expect(storeApp({ Capacitor: {} })).toBe(false)
    expect(storeApp({})).toBe(false)
  })
})
