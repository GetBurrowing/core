/**
 * EmbedCanvasScale — auto-scale a sandboxed embed iframe to fit its
 * container, and open a fullscreen overlay on tap-to-expand.
 *
 * Renders an `<iframe srcdoc=... sandbox="">` at its declared natural
 * design width, then applies CSS `transform: scale()` so the iframe
 * fits the available container width. On viewports wider than the
 * declared width, no transform is applied (scale capped at 1.0).
 *
 * If `data-min-scale` is present and the computed scale would fall
 * below it, the iframe renders at natural size with horizontal scroll
 * inside the wrapper instead — a "floor" so embeds never become
 * unreadably small.
 *
 * The wrapper element also embeds an expand button (`[data-embed-expand]`)
 * that opens a fullscreen overlay containing a fresh iframe with the
 * same srcdoc but with a viewport meta tag injected so mobile native
 * pinch-zoom works for detail inspection. That view is built by the
 * `embed_expand` island, fetched on the first tap. The overlay is a
 * dismissable_overlay layer: it closes on browser back, backdrop click,
 * Escape key, or the explicit Close button, one layer at a time.
 *
 * `phx-update="ignore"` on the wrapper means LiveView won't re-render
 * us out from under the inline styles the hook applies.
 *
 * SCRIPTED MODE (task 01a1316b-677a): a `scripts: true` embed's wrapper
 * carries `data-scripted-src="/proto/<id>/<version>/"` and no
 * `data-srcdoc`; its iframe is `<iframe src=... sandbox="allow-scripts">`
 * served under the sealed prototype CSP. In that mode this hook NEVER reads
 * or writes `srcdoc`: `srcdoc` wins over `src`, so writing script-bearing
 * HTML into it would run the script under the Burrow page's CSP instead of
 * the sealed one. `updated()` moves `iframe.src` when the version changes,
 * and the expand overlay frames the same `src` with the same sandbox. The
 * mode is fixed at mount (the server gives each mode its own wrapper id, so
 * toggling `scripts` replaces the element rather than updating it).
 */
import { openLayer, CLOSE_BAR_CLASS, CLOSE_CONTROL_CLASS } from "../lib/dismissable_overlay.js"
import { loadIsland } from "../lib/load_island.js"

// The expanded view lives in the `embed_expand` island (js/lib/embed_expand.js),
// loaded on the first tap, so app.js carries only this call site.
const loadExpand = () => loadIsland("embed_expand", "__burrow_embed_expand")

export default {
  mounted() {
    this.iframe = this.el.querySelector("iframe")
    if (!this.iframe) return

    this.declaredWidth = parseInt(this.el.dataset.declaredWidth || "1080", 10)
    this.declaredHeight = parseInt(
      this.el.dataset.declaredHeight || "400",
      10,
    )
    const rawMinScale = this.el.dataset.minScale
    this.minScale =
      rawMinScale !== undefined && rawMinScale !== ""
        ? parseFloat(rawMinScale)
        : null

    this.applyScale = this.applyScale.bind(this)
    this.openExpand = this.openExpand.bind(this)

    this.scripted = this.el.dataset.scriptedSrc !== undefined
    this._appliedScriptedSrc = this.el.dataset.scriptedSrc || ""

    this.applyScale()

    // Track the srcdoc we've actually written to the iframe so updated()
    // can detect real changes vs. no-op re-renders. The wrapper's initial
    // server render already populated the iframe's srcdoc attribute, so
    // seed from the dataset (kept in sync with the iframe by the server).
    this._appliedSrcdoc = this.scripted ? "" : this.el.dataset.srcdoc || ""

    if (typeof ResizeObserver !== "undefined") {
      this.observer = new ResizeObserver(this.applyScale)
      this.observer.observe(this.el)
    } else {
      window.addEventListener("resize", this.applyScale)
    }

    const expandBtn = this.el.querySelector("[data-embed-expand]")
    if (expandBtn) {
      expandBtn.addEventListener("click", this.openExpand)
      this.expandBtn = expandBtn
    }
  },

  // Live-update path: morphdom patches the wrapper's `data-srcdoc`
  // attribute (and any declared-dim props) when the server re-renders
  // after a `:canvas_patched` broadcast. Because the wrapper carries
  // `phx-update="ignore"`, morphdom never touches the <iframe> child —
  // so the iframe's own `srcdoc` attribute is left frozen at whatever
  // the initial render produced. We must propagate the new srcdoc to
  // the iframe element ourselves by assigning the `srcdoc` PROPERTY
  // (forces the browser to reload the iframe with the new content).
  //
  // Gate duplicate writes: only assign when the dataset value actually
  // differs from what we last wrote. Otherwise a non-srcdoc patch
  // (e.g. dims changed, or some unrelated parent LV re-render) would
  // needlessly reload the iframe and flash a blank frame.
  updated() {
    if (!this.iframe) return

    // Refresh cached props in case dims/min-scale changed.
    this.declaredWidth = parseInt(this.el.dataset.declaredWidth || "1080", 10)
    this.declaredHeight = parseInt(
      this.el.dataset.declaredHeight || "400",
      10,
    )
    const rawMinScale = this.el.dataset.minScale
    this.minScale =
      rawMinScale !== undefined && rawMinScale !== ""
        ? parseFloat(rawMinScale)
        : null

    if (this.scripted) {
      // A new version is a new URL; phx-update="ignore" would otherwise
      // freeze the frame at the version it mounted with.
      const nextSrc = this.el.dataset.scriptedSrc || ""
      if (nextSrc && nextSrc !== this._appliedScriptedSrc) {
        this.iframe.src = nextSrc
        this._appliedScriptedSrc = nextSrc
      }
    } else {
      const nextSrcdoc = this.el.dataset.srcdoc || ""
      if (nextSrcdoc !== this._appliedSrcdoc) {
        this.iframe.srcdoc = nextSrcdoc
        this._appliedSrcdoc = nextSrcdoc
      }
    }

    this.applyScale()
  },

  destroyed() {
    // An island load still in flight opens nothing once the hook is gone.
    this._gone = true
    if (this.observer) this.observer.disconnect()
    else window.removeEventListener("resize", this.applyScale)

    if (this.expandBtn)
      this.expandBtn.removeEventListener("click", this.openExpand)

    // Going away with the overlay open (a navigation destroyed the hook):
    // forget the layer without history.back(), which would undo the
    // navigation itself.
    if (this.overlay) this.overlay.release()
  },

  applyScale() {
    if (!this.iframe) return

    const containerWidth = this.el.clientWidth
    if (!containerWidth) return

    const fitScale = Math.min(1.0, containerWidth / this.declaredWidth)

    if (this.minScale !== null && fitScale < this.minScale) {
      // Below the floor — render at natural size, allow horizontal scroll
      // inside the wrapper. No transform; the iframe stays its declared
      // pixel width and the wrapper provides the scroll affordance.
      this.iframe.style.transform = ""
      this.iframe.style.transformOrigin = ""
      this.iframe.style.width = this.declaredWidth + "px"
      this.iframe.style.height = this.declaredHeight + "px"
      this.el.style.height = this.declaredHeight + "px"
      this.el.style.overflowX = "auto"
      this.el.dataset.scaleApplied = "floor"
      this.el.dataset.scaleValue = "1"
    } else {
      // Apply the scale transform. Wrapper height shrinks proportionally so
      // we don't reserve unused vertical space.
      this.iframe.style.transform = `scale(${fitScale})`
      this.iframe.style.transformOrigin = "top left"
      this.iframe.style.width = this.declaredWidth + "px"
      this.iframe.style.height = this.declaredHeight + "px"
      this.el.style.height = this.declaredHeight * fitScale + "px"
      this.el.style.overflowX = "hidden"
      this.el.dataset.scaleApplied = fitScale < 1.0 ? "scaled" : "natural"
      this.el.dataset.scaleValue = String(fitScale)
    }
  },

  // Tap-to-expand: build a fullscreen overlay client-side. Pure DOM, no
  // server round-trip — keeps the embed kind self-contained and avoids
  // adding a fullscreen-canvas-id assign to every host LiveView.
  //
  // The wrapper that hosts inline embeds carries `phx-click="canvas_open"`
  // (it opens the canvas-detail panel when the inline canvas is clicked),
  // so clicks on the expand button must be stopped from bubbling. Without
  // this, both the expand overlay AND the panel-open event fire.
  //
  // The view is built by the `embed_expand` island (js/lib/embed_expand.js),
  // loaded on the first tap. A second tap while it loads joins the same load
  // and opens nothing more; a hook destroyed while it loads opens nothing; a
  // failed load leaves the next tap to try again. The island imports nothing
  // from app.js, so this hook hands it `openLayer` and the close-bar classes:
  // one overlay stack (task 01a2ba1f stage 1), so back, Escape, Close and a
  // backdrop tap each close exactly this one layer.
  //
  // Returns the load in flight (a test seam; callers ignore it).
  openExpand(e) {
    if (e) {
      e.preventDefault()
      e.stopPropagation()
    }
    if (this.overlay || this._expanding) return this._expanding

    // Test seam: vitest sets `_loadIsland` so no script tag is written.
    return (this._expanding = (this._loadIsland || loadExpand)().then(
      (mod) => {
        this._expanding = null
        // Sets this.overlay: { el, close(), release() }.
        if (!this._gone) mod.openExpandView(this, openLayer, CLOSE_BAR_CLASS, CLOSE_CONTROL_CLASS)
      },
      () => {
        this._expanding = null
      },
    ))
  },

  // Close the overlay as a person would: through its layer, so its history
  // entry is consumed and exactly one layer closes.
  closeExpand() {
    if (this.overlay) this.overlay.close()
  },
}
