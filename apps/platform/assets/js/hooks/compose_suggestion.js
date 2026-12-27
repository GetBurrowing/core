// ComposeSuggestion hook (task 01a2b499) — the composer's next-message
// suggestion. Mounted on `#compose-suggestion` (Partials.Composer). Two jobs:
//
// 1. Tell the server when a suggestion may be asked for: pushes
//    `composer_suggest_state` {visible, empty} (document.visibilityState, and
//    whether the field named by `data-field` holds any text) on mount and
//    whenever either changes. PlatformWeb.ChatLive.ComposerSuggestionHooks
//    asks for nothing while the page is hidden or the box has text.
// 2. Paint what the server sends in `data-text` / `data-key`. The element is
//    `phx-update="ignore"`: LiveView still merges its data attributes and a
//    MutationObserver hands each change on. The controller lives in the
//    `compose_suggestion` island, loaded on the first suggestion, so app.js
//    carries only this file.
import { hydrate, serialize } from "../lib/mention_field.js";
import { loadIsland } from "../lib/load_island.js";

const ComposeSuggestion = {
  mounted() {
    const field = document.getElementById(this.el.dataset.field);
    if (!field) return;
    this._field = field;
    this._state = null;

    this._report = () => {
      const visible = document.visibilityState === "visible";
      const empty = (serialize(field) || "") === "";
      const key = `${visible}:${empty}`;
      if (key === this._state) return;
      this._state = key;
      this.pushEvent("composer_suggest_state", { visible, empty });
    };

    this._sync = () => {
      const text = this.el.dataset.text || null;
      const key = this.el.dataset.key || null;
      if (this._ctl) return this._ctl.set(text, key);
      if (!text) return;
      loadIsland("compose_suggestion", "__burrow_compose_suggestion")
        .then((mod) => {
          if (!this._field || this._ctl) return;
          const coarse = !!(window.matchMedia && window.matchMedia("(pointer: coarse)").matches);
          this._ctl = new mod.SuggestionController(field, this.el, {
            hydrate,
            serialize,
            coarse,
            doc: document,
          }).attach();
          this._ctl.set(this.el.dataset.text || null, this.el.dataset.key || null);
        })
        .catch(() => {});
    };

    document.addEventListener("visibilitychange", this._report);
    if (typeof MutationObserver !== "undefined") {
      // Typing, a draft restored on a space switch and the clear after a
      // send all change the field's children.
      this._fieldObserver = new MutationObserver(this._report);
      this._fieldObserver.observe(field, { childList: true, subtree: true, characterData: true });
      this._observer = new MutationObserver(this._sync);
      this._observer.observe(this.el, { attributes: true, attributeFilter: ["data-text", "data-key"] });
    }

    this._report();
    this._sync();
  },

  updated() {
    if (this._sync) this._sync();
  },

  reconnected() {
    // A new LiveView process starts with the gates closed; say them again.
    this._state = null;
    if (this._report) this._report();
  },

  destroyed() {
    if (this._report) document.removeEventListener("visibilitychange", this._report);
    if (this._observer) this._observer.disconnect();
    if (this._fieldObserver) this._fieldObserver.disconnect();
    if (this._ctl) this._ctl.detach();
    this._observer = this._fieldObserver = this._ctl = this._field = null;
  },
};

export default ComposeSuggestion;
