// The app's one short status toast, placed just above the composer.
//
// It started in attach_stage.js ("Image attached"), and the message pill's
// Copy reused it. The offline guard (task 01a296f2 stage 3, ./offline_guard.js)
// needs the same toast in a quieter look, so it moved here and both callers
// use it. attach_stage.js re-exports `toast` so existing imports keep working.
//
// Variants:
//   * "inverse" (the default, unchanged): base-content fill with base-100
//     text, for a quick confirmation ("Image attached", "Copied").
//   * "surface": a base-200 surface with base-content text, a border-edge
//     outline (the border token) and an optional muted (text-subtle) icon.
//     This is information, not an error, so it has no destructive colour and
//     no primary fill.
//
// One toast per `id` at a time: a second call replaces the text and restarts
// the timer. role=status and aria-live=polite, so screen readers announce it
// without interrupting.

const COMPOSE_FORM_ID = "compose-form"

const BASE = "pointer-events-none fixed inset-x-0 z-50 mx-auto w-max rounded-box px-3 py-1.5 text-sm shadow-lg"

export const TOAST_VARIANTS = {
  inverse: `${BASE} bg-base-content text-base-100`,
  surface: `${BASE} flex max-w-[calc(100vw-2rem)] items-center gap-2 border border-edge bg-base-200 text-base-content`,
}

export function toast(
  text,
  { id = "attach-toast", role = null, ms = 2500, variant = "inverse", icon = null, doc = null, win = null } = {},
) {
  const d = doc || (typeof document === "undefined" ? null : document)
  if (!d) return
  const w = win || (typeof window === "undefined" ? null : window)
  let el = d.getElementById(id)
  if (!el) {
    el = d.createElement("div")
    el.id = id
    if (role) el.dataset.role = role
    el.setAttribute("role", "status")
    el.setAttribute("aria-live", "polite")
    el.className = TOAST_VARIANTS[variant] || TOAST_VARIANTS.inverse
    d.body.appendChild(el)
  }
  // Just above the composer, whatever its height. The tray that this toast
  // announces grows the composer a moment later, so place it again then.
  // Without a composer on the page it sits near the bottom, clear of the
  // reconnect pill at the top.
  const place = () => {
    if (!w) return
    const form = d.getElementById(COMPOSE_FORM_ID)
    const rect = form ? form.getBoundingClientRect() : null
    const top = rect ? rect.top : w.innerHeight - 140
    el.style.bottom = `${Math.max(w.innerHeight - top + 8, 8)}px`
    // Centred over the composer, not the window: on desktop the composer
    // sits in the right-hand pane, and a window-centred toast straddled the
    // chat list.
    if (rect && typeof rect.left === "number" && typeof rect.width === "number" && rect.width > 0) {
      el.style.left = `${rect.left + rect.width / 2}px`
      el.style.right = "auto"
      el.style.transform = "translateX(-50%)"
    }
  }
  place()
  setTimeout(place, 250)
  if (icon) {
    el.textContent = ""
    const glyph = d.createElement("span")
    glyph.className = `${icon} size-4 shrink-0 text-subtle`
    glyph.setAttribute("aria-hidden", "true")
    const label = d.createElement("span")
    label.textContent = text
    el.appendChild(glyph)
    el.appendChild(label)
  } else {
    el.textContent = text
  }
  el.hidden = false
  clearTimeout(el._timer)
  el._timer = setTimeout(() => {
    el.hidden = true
  }, ms)
  return el
}
