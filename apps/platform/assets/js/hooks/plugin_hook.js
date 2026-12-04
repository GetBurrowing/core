// PluginHook: the one core hook a runtime plugin's markup uses (ADR 0065,
// task 01a241aa stage 3). Core's hooks are compiled into app.js, and a
// runtime plugin arrives after that build, so its hooks cannot be. Instead a
// plugin ships `assets/plugin.js`, an ES module exporting
// `hooks = {Grid: {mounted() {...}, ...}}`, and marks an element
//
//   <div id="grid" phx-hook="PluginHook" data-plugin="sheets" data-hook="Grid">
//
// On mounted this hook imports /plugin-assets/<plugin>/plugin.js (served by
// PluginAssetController), cache-busted with the plugin's load time
// (`data-plugin-v` on the element or the nearest host above it, which
// ExtensionPageLive renders), and delegates mounted / updated / destroyed /
// disconnected / reconnected to `module.hooks[data-hook]` with `this` bound
// to this hook's LiveView context, so `this.el`, `this.pushEvent` and
// `this.handleEvent` work exactly as in a core hook.
//
// The import is asynchronous: an `updated` that arrives before the module
// has loaded is dropped (the plugin's `mounted` sees the current DOM), and a
// `destroyed` before then means the plugin's `mounted` never runs.
//
// If the import fails, or the module has no hook of that name, the element
// gets `data-plugin-js="failed"`, so the plugin's own CSS can show its
// server-rendered values read-only with "Editing is unavailable: this page's
// script didn't load." On success it gets `data-plugin-js="loaded"`.
// A LiveView patch of the element resets attributes the server does not
// render, so the hook puts the attribute back on every `updated` and
// `reconnected` (task 01a241aa stage 5: a commit's patch cleared it).
//
// The URL is built from the element's own data attributes, restricted to the
// plugin-name shape core's loader enforces; anything else is a failure, never
// an import of some other path.

const NAME = /^[a-z][a-z0-9_]{0,31}$/
const STAMP = /^[0-9]{1,16}$/
const CALLBACKS = ["updated", "destroyed", "disconnected", "reconnected"]

export function pluginScriptUrl(el) {
  const plugin = el.dataset.plugin
  if (!plugin || !NAME.test(plugin)) return null
  const host = el.dataset.pluginV ? el : el.closest && el.closest("[data-plugin-v]")
  const stamp = host && host.dataset.pluginV
  const query = stamp && STAMP.test(stamp) ? `?v=${stamp}` : ""
  return `/plugin-assets/${plugin}/plugin.js${query}`
}

export function createPluginHook(load = (url) => import(/* @vite-ignore */ url)) {
  const hook = {
    mounted() {
      this.__pluginImpl = null
      this.__pluginGone = false
      const url = pluginScriptUrl(this.el)
      const name = this.el.dataset.hook
      if (!url || !name) {
        this.__pluginJs = "failed"
        this.el.dataset.pluginJs = "failed"
        return Promise.resolve(false)
      }

      return Promise.resolve()
        .then(() => load(url))
        .then((module) => {
          const impl = module && module.hooks && module.hooks[name]
          if (!impl) throw new Error(`plugin hook ${name} not exported`)
          if (this.__pluginGone) return false
          this.__pluginImpl = impl
          this.__pluginJs = "loaded"
          this.el.dataset.pluginJs = "loaded"
          if (typeof impl.mounted === "function") impl.mounted.call(this)
          return true
        })
        .catch((error) => {
          if (!this.__pluginGone) {
            this.__pluginJs = "failed"
            this.el.dataset.pluginJs = "failed"
          }
          if (typeof console !== "undefined") console.warn("[PluginHook]", url, error)
          return false
        })
    },
  }

  for (const callback of CALLBACKS) {
    hook[callback] = function () {
      if (callback === "destroyed") this.__pluginGone = true
      if (this.__pluginJs && (callback === "updated" || callback === "reconnected")) {
        this.el.dataset.pluginJs = this.__pluginJs
      }
      const impl = this.__pluginImpl
      if (impl && typeof impl[callback] === "function") impl[callback].call(this)
    }
  }

  return hook
}

export default createPluginHook()
