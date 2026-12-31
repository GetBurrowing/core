// The expanded embed view (task 01a2ba1f): the full-window overlay an
// EmbedCanvasScale embed opens on tap-to-expand. It ships in the
// `embed_expand` island (js/embed_expand_island.js), NOT app.js; the hook
// loads it through js/lib/load_island.js on the first tap.
//
// It imports nothing. In particular it must never import
// lib/dismissable_overlay.js: that module holds the one list of open
// overlays, and a second copy bundled here would keep its own list, so Back
// and Escape would close the wrong layer. The hook passes `openLayer` and the
// close-bar class names in (test/no_embed_expand_in_app_bundle_test.mjs
// guards both halves).
//
// The overlay is a dismissable_overlay layer: opening it pushes one history
// entry, so the phone's back closes the overlay and nothing under it; Escape,
// the Close control and a backdrop tap each close exactly this one layer. Its
// bar carries the shared close-bar class, padded by the top safe-area inset,
// so Close always sits below the status bar, and Close carries the close
// control class (at least 44x44). Colour comes from semantic tokens only: a
// base-content scrim, a base-100 bar and a solid base-100 Close with the edge
// border, so it reads in light and dark.

// The phone range, matching Tailwind's lg breakpoint (max-width: 1023.98px).
export const PHONE_QUERY = "(max-width: 1023.98px)"

function phoneWidth() {
  const w = globalThis.window
  return !!(w && typeof w.matchMedia === "function" && w.matchMedia(PHONE_QUERY).matches)
}

// Inject `<meta name="viewport">` if not already present, so mobile
// pinch-zoom works inside the expanded iframe. Mockups authored without a
// viewport meta default to desktop layout otherwise.
export function injectViewportMeta(srcdoc) {
  if (!srcdoc) return srcdoc
  if (/<meta\s+name=["']viewport["']/i.test(srcdoc)) return srcdoc

  const tag = '<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=yes">'

  if (/<head[^>]*>/i.test(srcdoc)) {
    return srcdoc.replace(/<head([^>]*)>/i, `<head$1>${tag}`)
  }
  if (/<html[^>]*>/i.test(srcdoc)) {
    return srcdoc.replace(/<html([^>]*)>/i, `<html$1><head>${tag}</head>`)
  }
  return tag + srcdoc
}

// Build the overlay for an EmbedCanvasScale `hook`, append it to the body,
// open it as a layer and set it as `hook.overlay`, a view with `close()` (as a
// person would: through the layer, so its history entry is consumed) and
// `release()` (the hook is going away: forget the layer without
// history.back(), which would undo the navigation itself). The layer closing
// (back, Escape, Close, a backdrop tap) removes the overlay and clears
// `hook.overlay`.
//
// From the hook it reads the embed: `scripted`, `_appliedScriptedSrc`,
// `el.dataset.srcdoc`, `declaredWidth`, `declaredHeight`, and `expandBtn`
// (where focus returns). A scripted embed frames the same /proto src with the
// same seal as the inline frame and never gets a srcdoc; a srcdoc embed gets
// the viewport meta. `openLayer`, `barClass` and `controlClass` are
// lib/dismissable_overlay.js's, passed by the hook (see above).
export function openExpandView(hook, openLayer, barClass, controlClass) {
  const doc = document
  const scripted = hook.scripted
  const overlay = doc.createElement("div")
  overlay.setAttribute("data-embed-expand-overlay", "")
  overlay.setAttribute("role", "dialog")
  overlay.setAttribute("aria-modal", "true")
  overlay.setAttribute("aria-label", "Expanded canvas")
  overlay.setAttribute("class", "bg-base-content/80")
  Object.assign(overlay.style, {
    position: "fixed",
    inset: "0",
    zIndex: "9999",
    display: "flex",
    flexDirection: "column",
    padding: "0",
  })

  let handle
  const view = {
    el: overlay,
    close: () => handle.close(),
    release() {
      handle.release()
      remove()
    },
  }
  const remove = () => {
    overlay.remove()
    if (hook.overlay === view) hook.overlay = null
  }

  // Close bar: below the status bar on a notched phone.
  const header = doc.createElement("div")
  header.setAttribute("data-embed-expand-bar", "")
  header.setAttribute("class", `${barClass} flex items-center justify-end bg-base-100 text-base-content`)
  const closeBtn = doc.createElement("button")
  closeBtn.type = "button"
  closeBtn.setAttribute("aria-label", "Close expanded canvas")
  closeBtn.setAttribute(
    "class",
    `${controlClass} inline-flex cursor-pointer items-center justify-center rounded-field border border-edge ` +
      "bg-base-100 px-4 text-sm font-semibold text-base-content focus-visible-ring",
  )
  closeBtn.textContent = "Close"
  closeBtn.addEventListener("click", (ev) => {
    if (ev) ev.preventDefault()
    view.close()
  })
  header.appendChild(closeBtn)

  // Scrollable iframe wrapper. The iframe renders at natural width; the
  // wrapper allows pan/scroll to inspect detail. On mobile, the injected
  // viewport meta enables pinch-zoom inside the iframe.
  const scroller = doc.createElement("div")
  scroller.setAttribute("class", "bg-base-100")
  Object.assign(scroller.style, {
    flex: "1 1 auto",
    overflow: "auto",
    display: "flex",
    justifyContent: "center",
  })
  scroller.addEventListener("click", (ev) => {
    if (ev.target === scroller) view.close()
  })

  const iframe = doc.createElement("iframe")
  if (scripted) {
    // Same seal as the inline frame; no viewport injection, because the
    // bytes are served by /proto and never pass through this code.
    iframe.setAttribute("sandbox", "allow-scripts")
    iframe.setAttribute("referrerpolicy", "no-referrer")
    iframe.src = hook._appliedScriptedSrc
  } else {
    iframe.setAttribute("sandbox", "")
    iframe.srcdoc = injectViewportMeta(hook.el.dataset.srcdoc || "")
  }
  // Below lg a srcdoc frame fills the space below the close bar: holding it
  // at the declared height while the width shrank to the phone made the
  // content reflow taller than the frame and clipped it, with a blank band
  // below. From lg up, and for scripted embeds at every width, the frame
  // keeps the embed's declared size (stage 1 follow-up per Moore).
  if (!scripted && phoneWidth()) {
    Object.assign(iframe.style, { width: "100%", height: "100%", border: "0", display: "block" })
  } else {
    Object.assign(iframe.style, {
      width: hook.declaredWidth + "px",
      height: hook.declaredHeight + "px",
      border: "0",
      display: "block",
      maxWidth: "100%",
    })
  }
  scroller.appendChild(iframe)

  overlay.appendChild(header)
  overlay.appendChild(scroller)
  doc.body.appendChild(overlay)
  hook.overlay = view

  // Escape is owned by the layer stack (it closes the top layer only).
  handle = openLayer({ el: overlay, closeControl: closeBtn, returnFocusTo: hook.expandBtn, onClose: remove })
  return view
}
