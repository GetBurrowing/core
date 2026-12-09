// Reload for a runtime plugin's page (ADR 0065 § 6, "Live notices").
//
// When a plugin is reloaded under an open page, the host shows "<Title> was
// updated. Reload to keep editing." Its Reload button dispatches
// `plugin:reload` (`JS.dispatch/1`), and this does a real
// `location.reload()`: the browser fetches the page again at the CURRENT
// URL, query included. A plugin may keep its own state in the query (the
// example plugin keeps the open sheet in `?sheet=`, set with
// `history.replaceState`), which the server never saw, so a server-side
// redirect to the page's path would drop it.
export const PLUGIN_RELOAD_EVENT = "plugin:reload"

export function installPluginPageReload(win = globalThis.window) {
  if (!win?.addEventListener) return () => {}

  const onReload = () => win.location.reload()
  win.addEventListener(PLUGIN_RELOAD_EVENT, onReload)
  return () => win.removeEventListener(PLUGIN_RELOAD_EVENT, onReload)
}
