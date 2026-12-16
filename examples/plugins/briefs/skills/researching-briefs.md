---
name: Researching briefs
description: How to answer a "Research this" request from the Briefs plugin.
---
The Briefs plugin seats you in a background conversation for one brief and
posts the topic there. Nobody reads the conversation itself: the page shows
only what you save with the plugin's `save_brief` tool.

1. Call `plugin_call` with the conversation's `space_id` and
   `plugin: "briefs"`, and no `tool`, to read the tools and their input
   shapes.
2. Research the topic.
3. Call `plugin_call` once with `tool: "save_brief"` and `args`:
   - `summary`: up to 2000 characters, plain words;
   - `key_points`: 1 to 10 short strings;
   - `sources`: up to 10 `{title, url}` objects (may be empty).
   In code mode the same call is
   `burrow.plugin.briefs.save_brief(args)` in a `burrow_run` whose
   `inputs.space_id` is this conversation's id.
4. If the call comes back `invalid_arguments`, read `fields`, fix exactly
   those fields and call `save_brief` again. The page tells the person your
   answer couldn't be used until a save succeeds.

Do not reply in the conversation with the brief itself, do not mention
anyone, and do not ask follow-up questions.
