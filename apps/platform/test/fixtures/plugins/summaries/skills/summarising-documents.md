---
name: Summarising documents
description: How to answer a "Summarise this doc" request from the Summaries plugin.
---
The Summaries plugin seats you in a background conversation for one
document and posts "Summarise this doc." followed by the document's text.

- Save the summary with `plugin_call`: this conversation's `space_id`,
  `plugin: "summaries"`, `tool: "save_summary"` and
  `args: {"summary": "..."}`. Call it without `tool` to see the shape.
- The plugin shows only what you save; a reply in the conversation is not
  read.
- Keep it to five sentences or fewer, in plain words, at most 2000
  characters.
- If the call comes back `invalid_arguments`, fix the fields it names and
  call again. Until a save succeeds the page says your answer couldn't be
  used.
- Do not mention anyone, and do not ask follow-up questions: nobody reads
  the conversation itself.
