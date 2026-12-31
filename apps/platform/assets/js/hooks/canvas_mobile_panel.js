/**
 * CanvasMobilePanel — the phone Live Canvas panel in chat
 * (`#canvas-mobile-overlay`, `canvas_overlay/1` in live/chat/partials.ex)
 * joins the dismissable_overlay stack (task 01a2ba1f stage 2).
 *
 * The panel is opened by assign only, so before this it had no history entry
 * of its own: a phone's back left the conversation instead of closing the
 * panel. Now, below lg only (`PHONE_QUERY`), mounting opens a layer:
 *
 *   - one history entry at the same url, so one back closes the panel and
 *     nothing else (the layer's onClose pushes "canvas_close"; the server
 *     handler is idempotent);
 *   - Escape closes it as the top layer;
 *   - the Close button (`[data-role=canvas-panel-close]`) closes through the
 *     handle, so its entry is consumed with exactly one history.back(). The
 *     button keeps its own `phx-click="canvas_close"`, so the layer's onClose
 *     does not push a second event for that tap;
 *   - destroyed() without a close (a bottom-bar navigation, a space switch,
 *     a server-side close) releases the layer: no onClose and no
 *     history.back(), which would undo the navigation itself.
 *
 * From lg up the hook opens no layer and adds no listener: the panel is
 * `lg:hidden` there and desktop back / Escape behave as before.
 */
import { openLayer } from "../lib/dismissable_overlay.js"

export const PHONE_QUERY = "(max-width: 1023.98px)"
export const CLOSE_SELECTOR = '[data-role="canvas-panel-close"]'

function phoneWidth() {
  const w = globalThis.window
  return !!(w && typeof w.matchMedia === "function" && w.matchMedia(PHONE_QUERY).matches)
}

export default {
  mounted() {
    this.handle = null
    this.closeBtn = null
    if (!phoneWidth()) return

    const doc = globalThis.document
    const opener = doc && doc.activeElement && doc.activeElement !== doc.body ? doc.activeElement : null

    // Set while the Close tap closes the layer: phx-click already sent
    // "canvas_close" for it.
    this.closingFromButton = false
    this.onCloseClick = () => this.closeFromButton()
    this.closeBtn = this.el.querySelector(CLOSE_SELECTOR)
    if (this.closeBtn) this.closeBtn.addEventListener("click", this.onCloseClick)

    this.handle = openLayer({
      el: this.el,
      closeControl: this.closeBtn,
      returnFocusTo: opener,
      onClose: () => {
        if (!this.closingFromButton) this.pushEvent("canvas_close", {})
      },
    })
  },

  closeFromButton() {
    const handle = this.handle
    if (!handle || !handle.isOpen()) return
    this.closingFromButton = true
    try {
      handle.close()
    } finally {
      this.closingFromButton = false
    }
  },

  destroyed() {
    if (this.closeBtn) this.closeBtn.removeEventListener("click", this.onCloseClick)
    this.closeBtn = null
    const handle = this.handle
    this.handle = null
    if (handle && handle.isOpen()) handle.release()
  },
}
