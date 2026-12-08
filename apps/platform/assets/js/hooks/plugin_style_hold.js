// Holds a runtime plugin's content until its stylesheets apply (task
// 01a25388). ExtensionPageLive wraps the plugin's nested view in
// `data-role="plugin-hold"` (display: contents) and, on a live navigation,
// marks it `data-plugin-hold`; an inline rule keeps the marked wrapper
// `visibility: hidden` and reveals it at HOLD_MS by itself, so content
// always shows even if this hook never runs.
//
// This hook does the exact release. It watches the host's kit and plugin
// stylesheet links and removes the mark (with `this.js()`, so the removal
// survives later patches) as soon as:
//   * every link has applied: `loaded`, in the same task when they already
//     have (a cached visit adds no blank frame);
//   * a link failed: a HEAD request tells a missing file (404, `missing`)
//     from anything else (`error`);
//   * HOLD_MS passed with a link still pending: `slow`. At HOLD_BOUND_MS
//     with it still pending: `error`. A stylesheet that applies after the
//     release: `late`.
// Each outcome is pushed as `"plugin_styles"` so the server shows the
// matching line. The kit link counts as applied when the head's kit link
// (`plugin-kit-css-head`, same href) has its sheet.
export const LOADING_LINE_MS = 400
export const HOLD_MS = 3000
export const HOLD_BOUND_MS = 15000

const HOLD_ATTR = "data-plugin-hold"

function linkApplied(link, doc) {
  if (link.sheet) return true
  if (link.dataset?.role !== "plugin-kit-css") return false
  const head = doc?.head?.querySelector?.('link[data-role="plugin-kit-css-head"]')
  return !!(head && head.sheet && head.getAttribute("href") === link.getAttribute("href"))
}

export async function classifyFailure(href, fetchFn) {
  try {
    const response = await fetchFn(href, { method: "HEAD", cache: "no-store" })
    return response && response.status === 404 ? "missing" : "error"
  } catch (_error) {
    return "error"
  }
}

export function createPluginStyleHold({
  doc = globalThis.document,
  fetchFn = (...args) => globalThis.fetch(...args),
  setTimer = (fn, ms) => globalThis.setTimeout(fn, ms),
  clearTimer = (id) => globalThis.clearTimeout(id),
} = {}) {
  return {
    mounted() {
      this.timers = []
      this.listeners = []
      this.released = false
      this.failed = false
      if (!this.el.hasAttribute(HOLD_ATTR)) return

      this.host = this.el.parentElement
      this.focusAtMount = doc?.activeElement ?? null
      const links = Array.from(
        this.host?.querySelectorAll?.(
          'link[data-role="plugin-kit-css"], link[data-role="plugin-css"]',
        ) ?? [],
      )
      this.pending = new Set(links.filter((link) => !linkApplied(link, doc)))

      if (this.pending.size === 0) {
        this.release("loaded")
        return
      }

      for (const link of this.pending) {
        const onLoad = () => this.settle(link)
        const onError = () => this.fail(link)
        link.addEventListener("load", onLoad)
        link.addEventListener("error", onError)
        this.listeners.push([link, onLoad, onError])
      }

      this.timers.push(
        setTimer(() => {
          if (!this.released) this.release("slow")
        }, HOLD_MS),
      )
      this.timers.push(
        setTimer(() => {
          // Not `failed`: a stylesheet that still arrives clears the line.
          if (this.pending.size > 0 && !this.failed) this.report("error")
        }, HOLD_BOUND_MS),
      )
    },

    settle(link) {
      if (!this.pending.delete(link)) return
      if (this.pending.size > 0 || this.failed) return
      if (this.released) this.report("late")
      else this.release("loaded")
    },

    async fail(link) {
      if (!this.pending.has(link)) return
      const state = await classifyFailure(link.getAttribute("href"), fetchFn)
      if (this.destroyedAt || this.failed) return
      this.failed = true
      if (this.released) this.report(state)
      else this.release(state)
    },

    release(state) {
      if (this.released) return
      this.released = true
      const js = this.js()
      js.removeAttribute(this.el, HOLD_ATTR)
      if (this.host) {
        js.removeAttribute(this.host, "aria-busy")
        const line = this.host.querySelector?.('[data-role="plugin-loading"]')
        if (line) js.setAttribute(line, "hidden", "")
      }
      this.afterRelease()
      this.report(state)
    },

    // Focus and anchors land once the content shows: an autofocus inside
    // the plugin only if focus has not moved since the navigation, and the
    // URL's #anchor scrolled to inside the host.
    afterRelease() {
      const active = doc?.activeElement ?? null
      if (active === this.focusAtMount || active === doc?.body) {
        const target = this.el.querySelector?.("[autofocus]")
        if (target?.focus) target.focus()
      }
      const hash = globalThis.location?.hash
      if (hash && hash.length > 1) {
        let anchor = null
        try {
          anchor = this.el.querySelector?.(`[id="${CSS.escape(decodeURIComponent(hash.slice(1)))}"]`)
        } catch (_error) {
          anchor = null
        }
        if (anchor?.scrollIntoView) anchor.scrollIntoView({ block: "start" })
      }
      this.rememberView()
    },

    // F3c: the content in view stays where it was when a late stylesheet
    // restyles it and the line above it leaves. The first leaf element at
    // the host's top edge is recorded at the release and on each scroll; after
    // the server's reply to `late`, the host is scrolled back so that
    // element sits where it was.
    rememberView() {
      if (!this.host?.getBoundingClientRect) return
      const record = () => {
        const top = this.host.getBoundingClientRect().top
        // A leaf: a container's top moves only with what is above the
        // container, not with what is restyled inside it.
        const child = Array.from(this.el.querySelectorAll?.("*") ?? []).find(
          (node) => node.childElementCount === 0 && node.getBoundingClientRect().bottom > top,
        )
        this.anchor = child ? { node: child, offset: child.getBoundingClientRect().top - top } : null
      }
      record()
      this.host.addEventListener("scroll", record, { passive: true })
      this.listeners.push([this.host, record, null, "scroll"])
    },

    restoreView() {
      const anchor = this.anchor
      if (!anchor || !anchor.node.isConnected || !this.host) return
      const top = this.host.getBoundingClientRect().top
      const offset = anchor.node.getBoundingClientRect().top - top
      this.host.scrollTop += offset - anchor.offset
    },

    report(state) {
      if (state === "late") {
        this.pushEvent("plugin_styles", { state }, () => this.restoreView())
      } else {
        this.pushEvent("plugin_styles", { state })
      }
    },

    destroyed() {
      this.destroyedAt = true
      for (const id of this.timers ?? []) clearTimer(id)
      this.timers = []
      for (const [target, a, b, kind] of this.listeners ?? []) {
        if (kind === "scroll") {
          target.removeEventListener("scroll", a)
        } else {
          target.removeEventListener("load", a)
          target.removeEventListener("error", b)
        }
      }
      this.listeners = []
    },
  }
}

export default createPluginStyleHold()
