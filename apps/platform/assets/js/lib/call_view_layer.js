// The phone call view's back (task 01a2ba9f stage 4). Built into the
// `call_view_layer` island (js/call_view_layer_island.js), NOT app.js, and
// started by the `CallViewLayer` hook (js/hooks/index.js), which passes in
// dismissable_overlay.js's `openLayer`: an island must not import that
// module, because a second copy would be a second history owner.
//
// While the in-chat call view (`#quickmeet-mobile-overlay`) shows below lg,
// it is one dismissable layer. So the browser's back, the iOS edge swipe and
// Escape MINIMIZE the call (the call carries on behind the strip) instead of
// leaving the chat. The view's own "Chat" button and the iPhone app's native
// Back (which clicks that button, `data-native-back="close"`) minimize on
// the server first; the layer then closes without a second push and drops
// its own history entry.
//
// The server decides whether the view shows (`data-call-view-open`, already
// gated to the call's own space). This only follows it:
//   * shown, below lg, no layer yet: open one. Not while the URL still
//     carries `?call=open`: the server strips it with a replace patch, and
//     the layer's entry must be pushed AFTER that, or back would land on a
//     `?call=open` entry and reopen the view (Moore, stage 1);
//   * hidden by the server, or the element gone: close the layer when the
//     page is still where it was opened (consume its entry), and only forget
//     it when a navigation moved the page (going back would undo that).

export const PHONE_QUERY = "(max-width: 1023.98px)"
export const WAIT_MS = 50
export const WAIT_TRIES = 40

const hasCallParam = (win) => /[?&]call=open(&|$)/.test(win.location.search || "")

export function attach(hook, openLayer, win = window) {
  const el = hook.el
  if (!el || el.isConnected === false) return null
  let layer = null
  let href = null
  let quiet = false
  let timer = null
  let tries = 0
  let gone = false

  const shown = () => el.getAttribute("data-call-view-open") === "true"
  const phone = () => !!(win.matchMedia && win.matchMedia(PHONE_QUERY).matches)

  const minimize = () => {
    hook.pushEvent("call_view_minimize", {})
    el.dispatchEvent(new win.CustomEvent("meeting-presence:minimized", { bubbles: true }))
  }

  const drop = () => {
    if (!layer) return
    const current = layer
    layer = null
    if (win.location.href === href) {
      quiet = true
      current.close()
      quiet = false
    } else {
      current.release()
    }
  }

  const sync = () => {
    clearTimeout(timer)
    timer = null
    if (gone) return
    if (!shown()) {
      tries = 0
      drop()
      return
    }
    if (layer || !phone()) return
    if (hasCallParam(win) && tries < WAIT_TRIES) {
      tries += 1
      timer = setTimeout(sync, WAIT_MS)
      return
    }
    tries = 0
    href = win.location.href
    layer = openLayer({
      el,
      closeControl: el.querySelector('[data-role="quickmeet-minimize"]'),
      onClose: () => {
        layer = null
        if (!quiet) minimize()
      },
    })
  }

  hook.updated = sync
  hook.destroyed = () => {
    gone = true
    clearTimeout(timer)
    drop()
  }
  sync()
  return { sync, layer: () => layer }
}
