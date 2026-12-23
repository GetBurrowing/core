# Switching an agent to another harness

`Platform.Agents.NativeAgents.set_harness/2` moves a native agent between Claude
Code, Codex and an OpenAI-compatible endpoint. No page offers it for agents other
than Burrow, which goes through it whenever its owner picks another provider.

## What happens to the instructions

Claude Code reads `CLAUDE.md`, the others `AGENTS.md`. The new file is Burrow's own
text for that harness, then what the owner had written into the old one, under
"Your owner's instructions" (`Platform.Agents.CarriedInstructions`, task 01a29f4c).

* Burrow's own text is recognised block by block, in every wording it has had.
  Anything not recognised is taken for the owner's and kept.
* The old file stays in the store. The new harness's file is overwritten, also one
  from an earlier time on that harness.
* Only what is saved in Burrow counts, not what the agent changed on its disk.

## Imports

Claude Code loads a file named on a line of its own (`@SOUL.md`). The other
harnesses don't, so for them the file is copied into the instructions. Only files
stored for the same agent are copied, never one from a disk or of another agent. A
file that isn't stored, or no longer fits, is named in a sentence instead.

**The copy does not follow the original.** After a switch to Codex, a change to
`SOUL.md` doesn't reach the agent: change the text in `AGENTS.md`. Switching back to
Claude Code keeps the copied text and does not bring the `@SOUL.md` line back. The
builder's own character (`IDENTITY.md` and `SOUL.md` of a character agent) is not
affected: saving it in the builder updates the instructions on every harness.

Codex reads the first 32 KiB of `AGENTS.md` and drops the rest without a word. Files
are copied in only up to 32,000 bytes. An owner's own text is never cut; core logs a
warning when the file is longer than Codex reads.

## When the wording of a seeded file changes

Add the new blocks to `apps/platform/priv/agent_templates/known_blocks.sha256` and
keep the old ones: files seeded earlier still have them. A test
(`carried_instructions_test.exs`, C11) fails until that is done and prints the lines.
