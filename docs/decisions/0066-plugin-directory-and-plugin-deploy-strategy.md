# ADR 0066: The Plugin Directory and the `plugin` Deploy Strategy

- **Status:** Proposed
- **Date:** 2026-12-11
- **Owners:** Team
- **Task:** 01a26674-9128-7000-a4af-1a6c44eebd3e
- **Extends:** [ADR 0065](0065-runtime-plugins.md). Nothing in ADR 0065 changes: how an install
  loads plugins from its plugins folder is untouched. This ADR is a separate record rather than an
  ADR 0065 amendment so it does not collide with other in-flight edits to that file.

## Context

Plugin features are meant to be filed as ordinary backlog tasks and ship as plugins, with no core
release and no core merge in their path. Before this ADR there was nowhere to ship them to. The
only plugin location was each install's own plugins folder (`Platform.Plugins.Config.plugins_dir/0`,
ADR 0065), where every subdirectory is one plugin. That folder cannot hold versions side by side,
and writing into a live install's folder is installing, not publishing.

## Decision

### 1. A versioned plugin directory held by core

`Platform.Plugins.Directory` is a database registry. It is not an on-disk folder, and no install's
plugins folder is read or written by it.

- **Versions are immutable.** `plugin_directory_versions` holds one row per published
  `(name, version)`: the files (relative path to UTF-8 text), their digest and their source
  (repository, commit, folder, task). The unique index on `(name, version)` is the no-overwrite
  guarantee. No code path updates or deletes a row, and a second insert is refused by the database,
  not by a check that runs before it. Publishing the same version with the same digest is an
  idempotent no-op; a different digest is `version_exists`.
- **A per-name current pointer.** `plugin_directory_entries` says which version is current. Moving it
  is the only mutable act. A composite foreign key `(name, current_version)` ->
  `plugin_directory_versions (name, version)` means it can only name a published version.
- **One digest algorithm.** The digest is `Platform.Plugins.Peer.fingerprint_files/1`, extracted
  from `Peer.fingerprint/1`. A node can compare the plugin it runs with a directory version without
  a second algorithm.
- **The version is the author's.** A plugin must define `def version, do: "<literal>"`, read from
  the AST at packaging time. Changed code under an unbumped version is refused, which is what makes
  "never overwrite" meaningful.

### 2. The `plugin` deploy strategy: publish first, then merge

A `plugin` deploy stage carries `test_pass` (the publish) and, when repositories resolve, one
repo-scoped `pr_merged` gate per repository, built by the same helpers as `pr_merge`. With no
repository it carries `test_pass` alone, never an empty list.

The publish runs before any merge. A failed package or publish fails `test_pass`, which fails the
stage and bounces the task back to `in_progress` before anything reaches the plugin repository's
main branch, the same position a CI failure holds under `pr_merge`. The published commit is the
branch tip recorded on the `pr_merged` gate, and the publisher refuses `branch_moved` if the branch
no longer points at it. So the PR that later merges is exactly the code that was published.

The publish itself is queued inside the plan engine's transaction (`Platform.Deploy.Plugin.enqueue/3`)
and performed after commit by `Platform.Plugins.Directory.Publisher`, which copies
`Platform.Mail.Outbox`'s `FOR UPDATE SKIP LOCKED` claim and resolves `test_pass` only while it is
still pending. Packaging (`Platform.Deploy.Plugin.Package`) reuses core's plugin rules (name, paths,
size limits, the namespace guard) and compiles nothing: compiling would load plugin code into the
platform VM, and compile and contract checks belong to the loader at install time.

**Known consequence.** The directory can hold, and point at, a version whose PR is later closed
unmerged. The passed evidence records how many `pr_merged` gates were still open at publish (`unmerged_pr_gates_at_publish`). Whether `current` should
advance only on `pr_merged` is left open.

### 3. Rollback is a republish

A rollback is a task with `deploy_target_config` `republish_version` set. Its deploy stage moves the
current pointer back to that already-published version with its original digest. No bytes are
rewritten, no row is created and no version is deleted. An unknown version fails `test_pass` with
`unknown_version`.

### 4. The publisher is off by default

Only the install that runs plugin deploys needs the publisher, so it starts only when that install
sets `config :platform, :plugin_publisher_enabled, true` (`PLUGIN_PUBLISHER_ENABLED=true`). Every
other install, customer installs included, runs no publisher. A `plugin` deploy on an install
without it stays queued with `test_pass` pending. Tests drive `run_once/1` themselves.

### 5. A request whose claimer dies is reclaimed

A claim flips a request `queued -> running`. If the node restarts mid-publish the row would stay
`running` and the task would sit in `deploying` forever. Every tick first puts any `running`
request older than a stale bound (`:plugin_publisher_stale_after_ms`, default 10 minutes, above a
worst-case download plus packaging) back to `queued`. Re-running is safe: a publish of the same
commit is idempotent on the same digest, and a republish only moves the pointer.

## Out of scope, decided later

- **Installing from the directory onto an install.** Whether installs pull from this install's
  directory over federation (ADR 0054, ADR 0062) or from the fleet distribution channel must be
  decided explicitly by that follow-up, not by default.
- Any change to how an install loads plugins (ADR 0065).
