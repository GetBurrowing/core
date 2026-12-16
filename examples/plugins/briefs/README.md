# Briefs: an example runtime plugin with declared tools

A person types a topic and presses **Research this**. An agent researches it
in a background conversation of its own and saves the result through the
plugin's declared tool `save_brief`; the page renders the saved brief. It is
the worked example for declared plugin tools
(`docs/decisions/0065-runtime-plugins.md`).

This folder is **not** part of any image. Nothing under `examples/` is
copied by a Dockerfile (`apps/platform/test/platform/plugins/images_exclude_examples_test.exs`
fails if one ever does), so an install has Briefs only after its admin puts
it in the plugins directory.

## What you are trusting

A runtime plugin is the install admin's code running with **core's full
authority**. It compiles into the core VM and can call anything core can.
The record store and the declared tools are conveniences, not a boundary,
and nothing here is sandboxed. Loading it is the same trust decision as
deploying a core change.

What core does enforce for a declared tool is **who may call it**: only an
agent seated in one of this plugin's background conversations, through the
one generic tool `plugin_call` (or its code-mode forms), and the plugin's
own page acting for a person. Core validates the arguments against the
declared shape before the function runs, bounds the run by a timeout and
size limits, and audits every call without storing argument values.

**Every member sees every brief.** `plugin_records` has no org, space or
owner column, so Briefs keeps one shared set of briefs per install.

## Install it

1. Find the plugins folder. With `PLATFORM_PLUGINS_DIR` unset it is
   `/data/platform/plugins` on the core data volume; if the install sets it
   to a path, use that path. If it is set to `off`, remove that first.
2. Copy this folder to `<plugins folder>/briefs`. The folder name must be
   `briefs`: the modules live in `Plugins.Briefs`.
3. Restart core, or call the `plugin_load` tool with `name: "briefs"`.
4. Members find Briefs in More. The first visit asks which agent does the
   research; the choice is kept in the plugin's `settings` record.

## The loop

1. **Ask.** The page mints one background conversation per brief
   (`Platform.Plugins.Spaces.get_or_create("briefs", brief_id)`), seats the
   chosen agent and posts the topic. The status reads
   `Asked <agent> · waiting to start`, then `<agent> is working · N min`.
2. **Research and save.** The agent reads the bundled skill
   `skills/researching-briefs.md`, calls `plugin_call` without a tool to see
   the shapes, then `save_brief` with `{summary, key_points, sources}`. In
   code mode: `burrow.plugin.briefs.save_brief(args)` with
   `inputs.space_id` set to the conversation's id.
3. **Render.** `Platform.Plugins.ToolCalls.subscribe("briefs")` delivers
   one outcome event per call. A save shows the brief under the provenance
   stamp `Researched by <agent> · 14:02`. Bad arguments show
   `<agent>'s answer couldn't be used. Ask again.` A failed or timed-out
   call, or 15 minutes with no save, shows `<agent> couldn't finish.` The
   page renders only from records, never from the conversation.
4. **Edit.** `Edit summary` calls the same `save_brief` through
   `ToolCalls.invoke/4` with a person caller, so a person's input is
   validated exactly like the agent's, and the stamp grows
   `· edited by <person> · 14:20`.

## Layout

```
briefs/
  lib/briefs/extension.ex          the Platform.Extension implementation
  lib/briefs/tools.ex              plugin_tools/0: save_brief and get_brief
  lib/briefs/data.ex               collections and every store call
  lib/briefs/page.ex               the LiveView at /m/briefs
  skills/researching-briefs.md     the skill the seated agent reads
  assets/plugin.css                styled only with core's CSS custom properties
  assets/icons/briefs.svg          the icon in More
  test/tools_test.exs              ExUnit tests, run through core's loader
```

## Data

Three collections in `Platform.Plugins.Store`, no SQL:

- `briefs`: `{summary, key_points, sources, agent_id, agent_name,
  researched_at, saved_at}` plus `edited_by` and `edited_at` after a
  person's edit. Written only by `save_brief`.
- `asks`: `{topic, status, asked_at, agent_id, agent_name, participant_id,
  reason}`, status one of `asked`, `working`, `done`, `failed`, `unusable`.
- `settings`: `{agent_id}` under the id `agent`.

## Tests

From core's `apps/platform`:

```
PLUGIN_DIR=/absolute/path/to/examples/plugins/briefs \
  mix test --include plugin_dir test/platform/plugins/plugin_dir_test.exs
```

loads this folder through the real loader and runs `test/*_test.exs`. The
page itself is tested by core's
`apps/platform/test/platform_web/live/briefs_example_plugin_test.exs`.
