// Holds a runtime plugin's content until its stylesheets apply (task
// 01a25388). ExtensionPageLive wraps the plugin's nested view in
// `data-role="plugin-hold"` (display: contents) and, on a live navigation
// or on a full load of a plugin that ships plugin.css, marks it
// `data-plugin-hold`; an inline rule keeps the marked wrapper
// `visibility: hidden` and reveals it at HOLD_MS by itself, so content
// always shows even if this hook never runs.
//
// This hook does the exact release. It watches the host's kit and plugin
// stylesheet links and removes the mark (with `this.js()`, so the removal
// survives later patches) as soon as:
//   * every link has applied: `loaded`, in the same task when they already
//     have. A link counts as applied when its sheet is there, when the dead
//     render's inline onload recorded it, or, for the kit, when the head's
//     kit link (`plugin-kit-css-head`, same href) has its sheet. A link is
//     never taken as applied from an earlier fetch of its URL: on a revisit
//     the new link element still loads before it applies, and releasing then
//     paints the content bare for those frames. A revisit is kept short by
//     the server instead (a stamped plugin asset is cacheable, so its load
//     needs no round trip);
//   * a link failed: a HEAD request tells a missing file (404, `missing`)
//     from anything else (`error`). On a full load the failure may have
//     happened before this hook mounted; the dead render's inline handlers
//     record it in `window.__pkCss`;
//   * HOLD_MS passed with a link still pending: `slow`. At HOLD_BOUND_MS
//     with it still pending: `error`. A stylesheet that applies after the
//     release: `late`. On a full load (`data-hold-entry="load"`) both are
//     counted from the navigation start, as the inline rule is.
// Each outcome is pushed as `"plugin_styles"` so the server shows the
// matching line.
//
// It also keeps the host scroller's position per history entry (in
// `history.state`), so back/forward lands where the person was, after the
// content shows.
export const LOADING_LINE_MS = 400
export const HOLD_MS = 3000
export const HOLD_BOUND_MS = 15000

const HOLD_ATTR = "data-plugin-hold"
const SCROLL_KEY = "pluginHostScroll"
const SCROLL_SAVE_MS = 150
const RESTORE_FRAMES = 120

function absoluteHref(link) {
  return link.href || link.getAttribute("href")
}

function recorded(link, win) {
  return win?.__pkCss?.[absoluteHref(link)]
}

function linkApplied(link, doc, win) {
  if (link.sheet) return true
  if (recorded(link, win) === "load") return true
  if (link.dataset?.role === "plugin-kit-css") {
    const head = doc?.head?.querySelector?.('link[data-role="plugin-kit-css-head"]')
    if (head && head.sheet && head.getAttribute("href") === link.getAttribute("href")) return true
  }
  return false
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
  win = globalThis.window,
  perf = globalThis.performance,
  fetchFn = (...args) => globalThis.fetch(...args),
  setTimer = (fn, ms) => globalThis.setTimeout(fn, ms),
  clearTimer = (id) => globalThis.clearTimeout(id),
  raf = globalThis.requestAnimationFrame?.bind(globalThis),
} = {}) {
  return {
    mounted() {
      this.timers = []
      this.listeners = []
      this.released = false
      this.failed = false
      this.host = this.el.parentElement
      this.watchScroll()
      if (!this.el.hasAttribute(HOLD_ATTR)) {
        this.restoreScroll()
        return
      }

      this.focusAtMount = doc?.activeElement ?? null
      const links = Array.from(
        this.host?.querySelectorAll?.(
          'link[data-role="plugin-kit-css"], link[data-role="plugin-css"]',
        ) ?? [],
      )
      this.pending = new Set(links.filter((link) => !linkApplied(link, doc, win)))

      const failedEarly = [...this.pending].find((link) => recorded(link, win) === "error")
      if (failedEarly) {
        this.fail(failedEarly)
      } else if (this.pending.size === 0) {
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

      // A full load's hold started at the navigation, not at this mount.
      const elapsed = this.el.dataset?.holdEntry === "load" ? Math.max(0, perf?.now?.() ?? 0) : 0
      this.timers.push(
        setTimer(
          () => {
            if (!this.released) this.release("slow")
          },
          Math.max(0, HOLD_MS - elapsed),
        ),
      )
      this.timers.push(
        setTimer(
          () => {
            // Not `failed`: a stylesheet that still arrives clears the line.
            if (this.pending.size > 0 && !this.failed) this.report("error")
          },
          Math.max(0, HOLD_BOUND_MS - elapsed),
        ),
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

    // Focus, anchors and the history scroll position land once the content
    // shows: an autofocus inside the plugin only if focus has not moved since
    // the navigation, the URL's #anchor scrolled to inside the host, else the
    // position this history entry was left at.
    afterRelease() {
      const active = doc?.activeElement ?? null
      if (active === this.focusAtMount || active === doc?.body) {
        const target = this.el.querySelector?.("[autofocus]")
        if (target?.focus) target.focus()
      }
      const hash = globalThis.location?.hash
      let anchor = null
      if (hash && hash.length > 1) {
        try {
          anchor = this.el.querySelector?.(`[id="${CSS.escape(decodeURIComponent(hash.slice(1)))}"]`)
        } catch (_error) {
          anchor = null
        }
      }
      if (anchor?.scrollIntoView) anchor.scrollIntoView({ block: "start" })
      else this.restoreScroll()
      this.rememberView()
    },

    // F9: the host's scrollTop, saved on this history entry as the person
    // scrolls, and restored when the entry is shown again (back/forward).
    watchScroll() {
      if (!this.host?.addEventListener || !win?.history) return
      const save = () => {
        if (this.scrollTimer) clearTimer(this.scrollTimer)
        this.scrollTimer = setTimer(() => {
          this.scrollTimer = null
          const state = win.history.state && typeof win.history.state === "object" ? win.history.state : {}
          try {
            win.history.replaceState(
              { ...state, [SCROLL_KEY]: { path: this.entryPath(), top: this.host.scrollTop } },
              "",
            )
          } catch (_error) {
            // A browser refusing replaceState (rate limit) only loses the restore.
          }
        }, SCROLL_SAVE_MS)
      }
      this.host.addEventListener("scroll", save, { passive: true })
      this.listeners.push([this.host, save, null, "scroll"])
    },

    entryPath() {
      const loc = win?.location
      return loc ? `${loc.pathname}${loc.search}` : ""
    },

    // The nested plugin view joins on its own, so its content can arrive
    // after this hook mounts or releases: retry on the next frames (up to
    // RESTORE_FRAMES) until the host is tall enough to reach the position.
    restoreScroll() {
      const saved = win?.history?.state?.[SCROLL_KEY]
      if (!saved || saved.path !== this.entryPath() || !this.host) return
      if (typeof saved.top !== "number" || saved.top <= 0) return
      let frames = 0
      const attempt = () => {
        if (this.destroyedAt) return
        this.host.scrollTop = saved.top
        if (Math.abs(this.host.scrollTop - saved.top) <= 1) return
        if (frames++ < RESTORE_FRAMES && raf) raf(attempt)
      }
      attempt()
    },

    // F3c: the content in view stays where it was when a late stylesheet
    // restyles it and the line above it leaves. The anchor is the first leaf
    // element whose top is at or below the visible top: the host's top edge,
    // or the bottom of the sticky style line while it covers the host's top
    // (a leaf under the line is not what the person sees). Its position from
    // the host's top is recorded at the release and on each scroll; after
    // the server's reply to `late`, the host is scrolled so that element
    // sits where it was on screen, which compensates both the restyle above
    // it and the line leaving.
    rememberView() {
      if (!this.host?.getBoundingClientRect) return
      const record = () => {
        const hostTop = this.host.getBoundingClientRect().top
        const notice = this.host.querySelector?.('[data-role="plugin-style-notice"]')
        const floor = notice?.getBoundingClientRect
          ? Math.max(hostTop, notice.getBoundingClientRect().bottom)
          : hostTop
        const child = Array.from(this.el.querySelectorAll?.("*") ?? []).find(
          (node) => node.childElementCount === 0 && node.getBoundingClientRect().top >= floor,
        )
        this.anchor = child
          ? { node: child, offset: child.getBoundingClientRect().top - hostTop }
          : null
      }
      this.recordView = record
      record()
      this.host.addEventListener?.("scroll", record, { passive: true })
      this.listeners.push([this.host, record, null, "scroll"])
    },

    restoreView() {
      const anchor = this.anchor
      if (!anchor || !anchor.node.isConnected || !this.host) return
      const top = this.host.getBoundingClientRect().top
      const offset = anchor.node.getBoundingClientRect().top - top
      this.host.scrollTop += offset - anchor.offset
    },

    // `late` restores the view once the server has removed the line. Every
    // other state may put the line up, so the view is recorded again once
    // the server's reply has been applied. Never at `late` itself: by its
    // load event the stylesheet has already restyled what is in view.
    report(state) {
      if (state === "late") {
        this.pushEvent("plugin_styles", { state }, () => this.restoreView())
      } else {
        this.pushEvent("plugin_styles", { state }, () => this.recordView?.())
      }
    },

    destroyed() {
      this.destroyedAt = true
      for (const id of this.timers ?? []) clearTimer(id)
      this.timers = []
      if (this.scrollTimer) clearTimer(this.scrollTimer)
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
