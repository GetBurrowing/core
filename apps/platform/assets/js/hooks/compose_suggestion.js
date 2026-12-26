// ComposeSuggestion hook (task 01a2b499) — the composer's next-message
// suggestion. Mounted on `#compose-suggestion` (Partials.Composer), whose
// `data-text` / `data-key` the server fills from
// `PlatformWeb.ChatLive.ComposerSuggestionHooks`. The element is
// `phx-update="ignore"`: LiveView still merges its data attributes, and a
// MutationObserver (the same arrangement ComposeInput uses for
// `data-draft-key`) hands each change to the controller in
// lib/compose_suggestion.js, which paints ghost text in the field named by
// `data-field` (fine pointer) or a chip in this element (touch).
import { hydrate, serialize } from "../lib/mention_field.js";
import { SuggestionController } from "../lib/compose_suggestion.js";

const ComposeSuggestion = {
  mounted() {
    const field = document.getElementById(this.el.dataset.field);
    if (!field) return;

    const coarse = !!(window.matchMedia && window.matchMedia("(pointer: coarse)").matches);
    this._ctl = new SuggestionController(field, this.el, {
      hydrate,
      serialize,
      coarse,
      doc: document,
    }).attach();

    this._sync = () => {
      if (this._ctl) this._ctl.set(this.el.dataset.text || null, this.el.dataset.key || null);
    };
    this._sync();

    if (typeof MutationObserver !== "undefined") {
      this._observer = new MutationObserver(this._sync);
      this._observer.observe(this.el, {
        attributes: true,
        attributeFilter: ["data-text", "data-key"],
      });
    }
  },

  updated() {
    if (this._sync) this._sync();
  },

  destroyed() {
    if (this._observer) this._observer.disconnect();
    if (this._ctl) this._ctl.detach();
    this._observer = null;
    this._ctl = null;
  },
};

export default ComposeSuggestion;
