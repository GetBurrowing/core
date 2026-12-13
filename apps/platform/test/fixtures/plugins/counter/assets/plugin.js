// Fixture: the module PluginHook imports for this plugin (ADR 0065).
export const hooks = {
  Counter: {
    mounted() {
      this.el.dataset.counterHook = "mounted"
    },
  },
}
