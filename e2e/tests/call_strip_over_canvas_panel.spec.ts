/**
 * The phone Live Canvas panel opens below the in-call strip (task 01a2ba9f,
 * Moore's review after the canvas merge).
 *
 * THE CLASH. Below lg the strip is raised to z 101 so no sheet covers it. The
 * canvas panel is `fixed inset-0 z-50`, so with a call running the strip lay
 * over the panel's top bar and the content under it: the version history's
 * Close hit the strip. app.css now starts the panel (and its version history)
 * at `--call-strip-bottom` while the strip is mounted, without a second
 * safe-area inset in its top bar.
 *
 * WHAT IT MEASURES. A 390x844 touch viewport with a 59px notch: every
 * `env(safe-area-inset-*)` in app.css is rewritten to the iPhone's value as
 * the stylesheet is served, since no desktop engine reports one. The call is
 * the dev evidence endpoint's state entry (the strip renders from it; no
 * LiveKit room is needed). Then `document.elementFromPoint` at the centre of
 * the panel's Close, its version-history Close, the bottom bar's first tab and
 * the strip's own Return to call must land on that control.
 *
 * Fixture: any chat with an inline canvas. Pass its chat path and canvas id
 * as FIXTURE_CANVAS_CHAT (e.g. /chat/general) and FIXTURE_CANVAS_ID; the
 * spec skips without them. Log in as the default dev user.
 */

import { test, expect, Page } from "@playwright/test"

const CHAT = process.env.FIXTURE_CANVAS_CHAT ?? ""
const CANVAS_ID = process.env.FIXTURE_CANVAS_ID ?? ""
const NOTCH = { top: "59px", bottom: "34px", left: "0px", right: "0px" }
const ENV_RE =
  /env\(\s*safe-area-inset-(top|bottom|left|right)\s*(?:,\s*[^()]*?(?:\([^()]*\))?[^()]*?)?\)/g

type Hit = { tappable: boolean; hit: string | null; top: number }

async function hit(page: Page, selector: string): Promise<Hit> {
  return page.evaluate((sel) => {
    const el = [...document.querySelectorAll(sel)].find((e) => e.getClientRects().length)
    if (!el) return { tappable: false, hit: "missing", top: -1 }
    const r = el.getBoundingClientRect()
    const h = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)
    const who = h ? h.tagName.toLowerCase() + (h.closest("#meeting-top-bar") ? " in #meeting-top-bar" : "") : null
    return { tappable: !!h && (h === el || el.contains(h)), hit: who, top: Math.round(r.top) }
  }, selector)
}

test("with a call running, the phone canvas panel and its controls sit below the strip", async ({ browser }) => {
  test.skip(!CHAT || !CANVAS_ID, "set FIXTURE_CANVAS_CHAT and FIXTURE_CANVAS_ID")

  const context = await browser.newContext({
    viewport: { width: 390, height: 844 },
    isMobile: true,
    hasTouch: true,
    deviceScaleFactor: 2,
  })

  await context.route(/\/assets\/css\/app\.css/, async (route) => {
    const response = await route.fetch()
    const body = (await response.text()).replace(ENV_RE, (_m, side: keyof typeof NOTCH) => NOTCH[side])
    await route.fulfill({ response, body, headers: { ...response.headers(), "content-type": "text/css" } })
  })

  const page = await context.newPage()
  await page.goto("/dev/login")

  const joined = await page.evaluate(async () => {
    const res = await fetch("/dev/meeting_evidence/join", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ kind: "chat_call", space_name: "Design sync" }),
    })
    return res.status
  })
  expect(joined).toBe(200)

  try {
    await page.goto(CHAT)
    await expect(page.locator("#meeting-top-bar")).toBeVisible()
    await page.locator(`[phx-click=canvas_open][phx-value-canvas-id='${CANVAS_ID}']`).first().tap()
    await expect(page.locator("#canvas-mobile-overlay")).toBeVisible()

    const stripBottom = await page.evaluate(() =>
      Math.round(document.getElementById("meeting-top-bar")!.getBoundingClientRect().bottom),
    )
    const panelTop = await page.evaluate(() =>
      Math.round(document.getElementById("canvas-mobile-overlay")!.getBoundingClientRect().top),
    )
    expect(panelTop).toBe(stripBottom)

    const close = await hit(page, "[data-role=canvas-panel-close]")
    const nav = await hit(page, ".bottom-nav a")
    const strip = await hit(page, "#meeting-top-bar [data-role=meeting-return]")
    console.log(JSON.stringify({ stripBottom, panelTop, close, nav, strip }))
    expect(close.tappable, `panel Close hit ${close.hit}`).toBe(true)
    expect(nav.tappable, `bottom bar hit ${nav.hit}`).toBe(true)
    expect(strip.tappable, `strip hit ${strip.hit}`).toBe(true)

    await page.locator("#canvas-mobile-overlay button[phx-click=canvas_versions_toggle]").first().tap()
    await expect(page.locator("[id^=canvas-versions-panel-mobile-]")).toBeVisible()
    const versions = await hit(page, "button[phx-click=canvas_versions_close]")
    console.log(JSON.stringify({ versions }))
    expect(versions.tappable, `version history Close hit ${versions.hit}`).toBe(true)
    expect(versions.top).toBeGreaterThanOrEqual(stripBottom)
  } finally {
    await page.evaluate(() => fetch("/dev/meeting_evidence/leave", { method: "POST" }))
    await context.close()
  }
})
