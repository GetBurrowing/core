defmodule Platform.Plugins.PrototypeSkill do
  @moduledoc """
  The body of the seeded skill "Turning a prototype into a plugin"
  (`0065-runtime-plugins.md`, task 01a246ee stage 1).

  It is a recipe that sits on top of "Writing a runtime plugin"
  (`Platform.Plugins.Skill`): it says in what order to read a published
  prototype and turn its screens, mocked data and buttons into a runtime
  plugin, and it points at the authoring skill's sections for the contract
  instead of restating it.

  `Platform.Skills.seed_defaults/0` inserts it from `do_default_skills/0`;
  migration `20261205190000_seed_prototype_to_plugin_skill` calls
  `seed_defaults/0` so an existing install gains it. The row is owned by
  `core` while nobody has edited it (task 01a246ee stage 2), so
  `Platform.Skills.refresh_core_defaults/0` brings it up to this body;
  migration `20261205220000_refresh_core_skills_for_prototype_skill` claims
  it on installs that ran the owner-column migration first. An edited row is
  the org's and keeps its text. It lives in a
  module so `test/platform/plugins/prototype_skill_contract_test.exs` can
  read it: every tool, `Module.fun/arity` and authoring-skill section it
  names must exist.

  A changed body reaches existing installs only through a migration that
  calls `Platform.Skills.refresh_core_defaults/0`;
  `test/platform/skills/seeded_refresh_test.exs` holds the hash of the
  shipped text and the version of the migration that last refreshed it, and
  fails when the body changes without both.
  """

  @doc "The skill's name."
  @spec name() :: String.t()
  def name, do: "Turning a prototype into a plugin"

  @doc "The skill's one-line description."
  @spec description() :: String.t()
  def description,
    do:
      "How to turn a published prototype into a runtime plugin: read its source, " <>
        "inventory its screens, mocked data and actions, map them to collections, " <>
        "pages and handlers, and prove the result loads. Builds on Writing a runtime plugin."

  @doc "The skill's markdown body."
  @spec body() :: String.t()
  def body do
    ~S'''
    # Turning a prototype into a plugin

    A prototype shows what a feature looks like; a runtime plugin makes it real
    inside the app, with stored data and working buttons. This skill is the
    order of work for getting from one to the other.

    **A runtime plugin runs with core's full authority**, exactly as the opening
    of Writing a runtime plugin and its section "What is forbidden" say. Where
    the code came from changes nothing: a plugin converted from a prototype is
    new code, and loading it is the same decision as loading any other plugin.

    The example used throughout is a small "Reading list" prototype: a list
    screen of books, a detail screen for one book, and an add button. Its books
    are a hard-coded array in `app.js`.

    ## Before you start

    Read the skill "Writing a runtime plugin" first, all of it. This skill
    refers to it for the contract and never repeats it: callbacks, folder
    layout, the namespace rule, the record store, shipping JavaScript and CSS,
    loading, and what is forbidden all live there. When the two seem to
    disagree, the authoring skill wins.

    ## Read the prototype

    1. Find it. Call `canvas_get` with mode full on the canvas that shows it and
       look for one of two nodes:
       - a prototype node, `{"type": "prototype", "props": {"prototype_id": "...", "version": 3}}`:
         a published multi-file bundle (no version prop means it follows the
         latest version);
       - a scripted embed node, `{"type": "embed", "props": {"scripts": true, "srcdoc": "...", "prototype_ref": {...}}}`:
         a single-file prototype whose whole HTML is the srcdoc.
    2. List its versions with `prototype_versions`.
    3. Read its files with `prototype_files`: without a path it returns the
       version's file list; with a path, that file's text. Images and fonts
       come back as metadata only.
    4. Pin the version you convert and write it down (prototype id and
       version number). If someone publishes a newer version mid-way, you are
       still converting the one you read.

    For the Reading list: the file list shows `index.html`, `app.js` and
    `app.css`; `app.js` holds the array of books and the click handlers.

    ## Inventory

    Before writing any plugin code, write a table with one row per item:

    | Kind | Item | Notes |
    | --- | --- | --- |
    | screen | each screen | what it shows |
    | navigation | each move between screens | what triggers it |
    | data | each piece of data shown | where the prototype gets it |
    | action | each button, form and gesture | what it changes |
    | mocked | each thing that is faked | mark it data, action or agent work |

    Mocked things are hard-coded lists, fake timers, canned AI replies, and
    buttons that only change what is on screen. Every mocked item is marked as
    data (it becomes records), action (it becomes a handler) or agent work (an
    agent must produce it).

    For the Reading list: two screens (list, detail); navigation from a row to
    its detail and back; the books array is mocked data; "Add book" is a
    mocked action (it pushes to the array and is lost on reload); a canned
    "Summary" paragraph on the detail screen is mocked agent work.

    ## Data

    Each mocked list or object becomes plugin records with a versioned shape.
    The mechanics (declaring a collection, its schema, its version and its
    upgrade steps, and what `Platform.Plugins.Store.put/4` returns) are in the
    section "Collections, schemas, versions and upgrade steps" of Writing a
    runtime plugin.

    Rule of thumb: one collection per kind of thing that has its own lifecycle
    or list screen; fields of the same thing stay in one record; never one
    collection per screen.

    For the Reading list: one `books` collection. The list screen and the
    detail screen both read it; title, author and a finished flag are fields of
    one book record, not three collections.

    ## Pages

    Prototype screens become the plugin's live pages, and the plugin gets its
    own entry in More (section "Showing up in More"). Keep the prototype's
    layout, but map every raw colour and font in it to core's colour and font
    settings (the CSS custom properties Rule zero lists), because prototypes
    usually hard-code them.

    Then follow the authoring skill's visual rules, one section each, instead
    of copying the prototype's look as-is:

    - section "Rule zero: style only with core CSS custom properties"
    - section "Rule 1: use the slots by meaning"
    - section "Rule 2: status is never colour-only"
    - section "Rule 3: truncation order, in plain CSS"
    - section "Rule 4: the state checklist"
    - section "Rule 5: look first-class in More"

    A prototype usually draws only the happy path. Rule 4's states (empty,
    loading, can't load, saving, save failed, and the rest) are yours to add.

    For the Reading list: the list screen and the detail screen become one
    page with a list view and a detail view; the empty state is one line and
    the "Add book" button.

    ## Actions

    Each mocked button becomes a real handler that writes records. For each
    one, decide two things and write them down:

    - Who may see the page: the permission on the live page and on its rail
      item (section "Showing up in More").
    - Who may act: check it in the event handler, on the server, before
      writing. A hidden button is not a permission check; anyone who can open
      the page can send the event.

    For the Reading list: "Add book" writes a new `books` record and the list
    re-reads the collection; "Mark finished" updates that one record. Both
    are open to anyone who can open the page, and the handler says so.

    ## Agent work

    This section lands with background spaces; until then, list every item you
    marked agent work under what was left out on purpose.

    ## Proving it

    1. Write the files with `plugin_write_file` and call `plugin_load`.
    2. If it fails, read the error and fix the files it names (section
       "Loading and reading the error").
    3. Walk every screen and every action in your inventory on the loaded
       plugin, including each Rule 4 state you can reach, at desktop and phone
       width.
    4. Write the list of what was left out on purpose, with a reason for each
       (for example: the canned summary, which needs agent work; a sort order
       the prototype showed but nobody uses). Put it where the person who asked
       for the conversion will read it.
    '''
  end
end
