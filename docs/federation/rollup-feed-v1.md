# Rollup formats, version 1

- **Status:** Proposed, with [ADR 0062](../decisions/0062-franchise-rollup-and-hosted-curator.md)
- **Task:** 01a23287-2955-7000-965b-4748cf1dcb57 (stage 1 writes this document)
- **Code:** `Platform.Rollup.Feed`, `Platform.Rollup.Limits`, `mix platform.rollup.export_feed`

This document defines three open formats:

1. **`burrow-rollup-feed` v1**: what one install (a location) says about itself. A location pushes
   it to its headquarters install, and any install can write it to a file.
2. **`burrow-rollup-kb` v1**: the export of a headquarters install's rolled-up knowledge base.
3. **`curator_api` 1**: the request and response a headquarters install exchanges with a curator.

They are documented so that a customer can leave with their data, and so that anyone can build their
own rollup or their own curator. Nothing in core checks a licence to read or write them.

## 1. `burrow-rollup-feed` v1

A feed is a UTF-8 [JSON Lines](https://jsonlines.org/) document. Line 1 is the header. Every other line
is one item. Each line ends in `\n`. Keys appear in the order listed below; a reader must not depend on
the order.

### 1.1 Header

Example (one line in the file; the test suite reads this exact line to check its key list):

```json
{"format":"burrow-rollup-feed","version":1,"install_id":"0190a1b2-0000-7000-8000-000000000001","install_name":"Example Location","base_url":"https://location.example","generated_at":"2026-12-01T12:00:00.000000Z","cursor_from":"2026-12-01T11:45:00.000000Z","cursor_to":"2026-12-01T12:00:00.000000Z","limits":[{"category":"space","target_id":"0190a1b2-0000-7000-8000-0000000000aa","set_by":{"display_name":"A. Admin"},"set_at":"2026-12-01T09:00:00.000000Z"}],"never_sent":["direct_messages","group_messages","execution_spaces","system_spaces","meeting_spaces","meeting_transcripts","vault_and_credentials","private_agent_notes","people_private_pages","product_docs","attachments_and_files","mail_and_calendar","user_emails_and_accounts"]}
```

| Key | Type | Meaning |
|---|---|---|
| `format` | string | Always `"burrow-rollup-feed"`. |
| `version` | integer | Always `1` for this document. |
| `install_id` | string (uuid) | The sending install. When linked, its Burrow Cloud install id; otherwise its root org id. |
| `install_name` | string | The sending install's display name. |
| `base_url` | string | The sending install's public URL. Item `url`s start with it. |
| `generated_at` | string (ISO 8601, UTC) | When the feed was built. |
| `cursor_from` | string or null | Lower bound, exclusive. `null` means the whole history. |
| `cursor_to` | string | Upper bound, inclusive. Equal to `generated_at`. The next feed's `cursor_from`. |
| `limits` | array | Every ACTIVE limit on the sending install (1.3). |
| `never_sent` | array of strings | The classes this install never sends, whatever its settings (1.4). |

### 1.2 Items

```json
{"kind":"message","id":"0190a1b2-0000-7000-8000-0000000000b1","source_path":"chat/0190a1b2-0000-7000-8000-0000000000c1/0190a1b2-0000-7000-8000-0000000000b1","space":{"id":"0190a1b2-0000-7000-8000-0000000000c1"},"title":null,"body":"Delivery came late again.","author":{"display_name":"A. Member"},"created_at":"2026-12-01T11:50:00.000000Z","updated_at":"2026-12-01T11:50:00.000000Z","url":"https://location.example/chat/floor"}
```

| Key | Type | Meaning |
|---|---|---|
| `kind` | string | `"page"`, `"journal_entry"`, `"message"` or `"tombstone"`. |
| `id` | string (uuid) | Stable id of the item on the sending install. Unique across kinds. |
| `source_path` | string or null | `page`: the wiki `file_key` (`org/page/...`, `project/<id>/page/...`, `space/<id>/page/...`). `journal_entry`: the day's virtual path `<namespace>/journal/<YYYY-MM-DD>.md`. `message`: `chat/<space id>/<message id>`. `null` on a tombstone. |
| `space` | object or null | `{"id": <space id>}` for a message and for a page or journal entry in a `space/<id>` namespace; otherwise `null`. Never a space name. |
| `title` | string or null | Page title (frontmatter `title`, else the file name without `.md`); `"Journal, <date>"` for a journal entry; `null` for a message or tombstone. |
| `body` | string or null | Markdown or plain text. `null` on a tombstone. |
| `author` | object or null | `{"display_name": string or null}`. Never an email address or account field. `null` on a tombstone. |
| `created_at` | string or null | ISO 8601. |
| `updated_at` | string | ISO 8601. Last edit; for a tombstone, when the item was deleted or withheld. |
| `url` | string or null | Where the item lives on the sending install. `null` on a tombstone. |
| `of` | string | Tombstones only: the `kind` of the item being retracted. |

An item with an `id` the receiver already holds replaces it when its `updated_at` is newer. A
**tombstone** tells the receiver to delete the item with that `id` now. A tombstone carries no title,
body, path, author, url or name. A feed may repeat a tombstone or retract an id the receiver never
had; both are no-ops.

### 1.3 Limits

A limit is set by an admin of the sending install (`Platform.Rollup.Limits`). It is applied on the
sending install before anything leaves it, and it is announced in the header so the receiver can say
that its picture is limited.

| Field | Values |
|---|---|
| `category` | `"space"` (one channel), `"messages"`, `"journal"` or `"pages"` (the whole category) |
| `target_id` | the space id for `"space"`; `null` otherwise |
| `set_by` | `{"display_name": string or null}` |
| `set_at` | ISO 8601 |

A `"space"` limit withholds the channel's messages and every page and journal entry in its
`space/<id>` namespace. A limited space is named ONLY by its id; its name is never sent, so a receiver
can say "1 space is limited" and nothing more.

When a limit is set after `cursor_from`, the feed carries a tombstone for every item it now withholds.
When a limit is cleared after `cursor_from`, the feed carries every item it had withheld again,
whatever the item's age, unless another active limit still covers it.

### 1.4 Never sent

The feed is built from an **allow-list** of three sources: org, project and channel-space wiki pages;
journal entries in those namespaces; and messages in channel spaces. Anything else is never sent, and
the header lists these classes by name:

| `never_sent` value | What it covers |
|---|---|
| `direct_messages` | spaces with `is_direct` true, or of kind `dm`, whatever their kind says |
| `group_messages` | spaces of kind `group` |
| `execution_spaces`, `system_spaces`, `meeting_spaces` | spaces of those kinds, and `guest_meeting` |
| `meeting_transcripts` | recorded meeting transcripts and summaries |
| `vault_and_credentials` | the vault and every credential |
| `private_agent_notes` | `space/<id>/private/...` |
| `people_private_pages` | `org/page/people/<slug>/private.md`, and any page with a `readers:` restriction |
| `product_docs` | `burrow/` pages, which every install already has |
| `attachments_and_files` | attachment rows and file bytes |
| `mail_and_calendar` | mail, calendar data and mail-bound spaces |
| `user_emails_and_accounts` | user accounts and email addresses (only display names travel) |

Archived spaces, spaces scheduled for deletion, and spaces an external member shares are not carried
either. A table added to Burrow later is not carried until the allow-list names it.

### 1.5 Transport

The format is transport-neutral. In the franchise rollup (ADR 0062) a location POSTs the feed body to
its headquarters install over HTTPS with a bearer token issued by Burrow Cloud. Writing it to a file
needs nothing:

```
mix platform.rollup.export_feed --out PATH [--since ISO8601]
```

The push, as core implements it:

- `POST <headquarters>/api/rollup/v1/feed`, `content-type: application/x-ndjson`,
  `authorization: Bearer <brf_ token>`, the body exactly as above.
- `200 {"status":"accepted","items":n,"deleted":n}` stores the batch. Items are kept per
  (location, item id) and replaced only when `updated_at` moves forward, so a replayed batch is a
  no-op. A `tombstone` deletes the item at once, and every header limit deletes the items it covers at
  once (a `space` limit: items whose `space.id` is the target; a category limit: every item of that
  kind).
- `401 unauthorized`: the token matches no location of this headquarters. `410 unlinked`: the
  location was unlinked. `400 malformed`: the body is not feed v1. `413 too_large`.
- On an install that is not headquarters the route does not exist: the answer is that install's
  ordinary 404.
- The location keeps the exact bytes of every push for 90 days and can export them in this format.

## 2. `burrow-rollup-kb` v1

The export of a headquarters install's rolled-up knowledge base: a gzip-compressed tar archive.

```
burrow-rollup-kb/
  manifest.json
  entries/
    <key>.md
```

`manifest.json`:

```json
{"format":"burrow-rollup-kb","version":1,"generated_at":"2026-12-01T12:00:00.000000Z","install_id":"0190a1b2-0000-7000-8000-000000000002","install_name":"Example Headquarters","locations":[{"install_id":"0190a1b2-0000-7000-8000-000000000001","name":"Example Location","base_url":"https://location.example"}],"entries":[{"key":"opening-checklist","path":"entries/opening-checklist.md","title":"Opening checklist","curator_version":"v1"}]}
```

Each `entries/<key>.md` is Markdown with YAML frontmatter:

```markdown
---
title: Opening checklist
sources:
  - location_name: Example Location
    location_url: https://location.example
    item_url: https://location.example/org_memory/org/page/opening-checklist.md
as_of: 2026-12-01T12:00:00Z
curator_version: v1
---

## Example Location

The section body, as the curator returned it.
```

`key` is unique within an archive and safe as a file name (`[a-z0-9-]`). One `##` section per source
location, in the order the curator returned them. An importer recreates entries from the frontmatter
and sections; nothing else in the archive is required.

## 3. `curator_api` 1

A headquarters install sends feed items to a curator and stores what comes back. The curator holds the
method; the headquarters install holds the data. Anyone may implement a curator against this contract.

**Request.** `POST <curator base_url>/curate`, `content-type: application/json`, a bearer token, body
at most 5 MB:

```json
{"curator_api":1,"items":[{"kind":"page","id":"...","source_path":"...","space":null,"title":"Opening checklist","body":"...","author":{"display_name":"..."},"created_at":"...","updated_at":"...","url":"...","location":{"install_id":"...","name":"Example Location","base_url":"https://location.example"}}],"context_entries":[{"key":"opening-checklist","title":"Opening checklist","sections":[{"source_item_ids":["..."],"location_install_id":"...","body":"..."}]}]}
```

- `items`: feed items (1.2), each with the `location` it came from. Tombstones are not sent; the
  headquarters install applies them itself.
- `context_entries`: existing entries the items may touch, so the curator can merge instead of
  duplicating. Core does not guess which ones: it sends the entries citing an item in the batch
  first, then every other stored entry, newest first, while the request stays under its budget
  (`Platform.Rollup.Curation`).

**Response** `200`:

```json
{"curator_version":"v1","upserts":[{"key":"opening-checklist","title":"Opening checklist","sections":[{"source_item_ids":["..."],"location_install_id":"...","body":"..."}]}],"deletes":["old-key"]}
```

The headquarters install replaces each upserted entry whole, deletes each listed key, and records
`curator_version` on every entry it writes.

**Errors.** `401` for an unknown or revoked token; `409 {"error":"rollup_lapsed"}` when the
headquarters install's licence has lapsed; `413` over the size limit. On any error or timeout the
headquarters install keeps the items queued and retries; nothing is lost.

**What a curator keeps.** The vendor's curator is stateless: it stores no item content, title or name, and
keeps only a metadata log (install ids, counts, bytes, duration, outcome, `curator_version`) for 30
days. This is a property of the vendor's service, stated in its contract, and not something the format can
enforce for other curators.
