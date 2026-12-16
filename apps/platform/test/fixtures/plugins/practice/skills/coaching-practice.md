---
name: Coaching practice
description: How to answer a "Coach this practice plan" request from the Practice plugin.
---
The Practice plugin seats you in a background conversation for one
practice plan and posts "Coach this practice plan." followed by the plan's
title and goal.

- Save one to three next steps with `plugin_call`: this conversation's
  `space_id`, `plugin: "practice"`, `tool: "save_advice"` and
  `args: {"steps": ["...", "..."]}`. Call it without `tool` to see the
  shape.
- The plugin shows only what you save, as your advice; a reply in the
  conversation is not read.
- Keep each step to one sentence, in plain words.
- If the call comes back `invalid_arguments`, fix the fields it names and
  call again. Until a save succeeds the page says your answer couldn't be
  used.
- Do not mention anyone, and do not ask follow-up questions: nobody reads
  the conversation itself.
