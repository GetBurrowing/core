# ADR 0062: Franchise Rollup to Headquarters, with a Hosted Curator

- **Status:** Proposed
- **Date:** 2026-12-02
- **Owners:** Team
- **Task:** 01a23287-2955-7000-965b-4748cf1dcb57 (stage 1 this record, the feed format, exclusions
  and limits; stage 2 the curator, link and licence in Burrow Cloud; stage 3 the link, child push and
  headquarters intake in core; stage 4 curation calls, the rolled-up store, search and exports; stage 5
  the screens).
- **Related:** [ADR 0054](0054-install-to-install-federation.md) (peer federation),
  [ADR 0055](0055-extension-contract-and-build-time-modules.md) (build-time extensions), the draft
  hub-and-spoke ADR 0059 on task branch `task/01a199b2-e7df-7000-b6a9-99ba1746bd79` (unmerged), and the
  format document [`docs/federation/rollup-feed-v1.md`](../federation/rollup-feed-v1.md).

## Numbering

0062 was free on `main` (ec6ec7f3) and on every `origin/task/*` branch when this file was committed.
0059 is taken twice on open branches, 0060, 0061 and 0063 are taken. Cite this record by filename.

## Context

The founder's decision of 2026-12-01: franchise locations each run their own free install and roll
up to a headquarters install. The cross-install curator is **hosted by the vendor**, the **franchisor
pays**, and headquarters sees **everything by default, with knobs to limit**. Later the same day: this
is an enterprise sale with a contract and white-glove deployment, and the curator must stay
**inscrutable and private**. The founder accepted splitting the method from the data; the coordinator
relayed that the infrastructure owner agreed to a vendor-only curator.

Standing design goal: someone could build this again on the open format; our answer is "why would
you". We win by being simpler and better curated, not by hiding a format.

### Premise checks (core `main` f4792624, re-checked at ec6ec7f3; Burrow Cloud `main` e9a91fb2)

- **No hierarchy of installs exists.** `Platform.Federation.Peers.Peer` has the statuses
  pending_outbound, pending_inbound, active and revoked, and no kind or role. ADR 0054 (Proposed) is one
  shared space between two installs.
- **The draft ADR 0059** (hub-and-spoke over 0054 envelopes) is unmerged; its task has been blocked
  since 2026-11-02.
- **Nothing exports wiki or journal content.** The Historian makes no outbound HTTP; the only exporter
  is the canvas Markdown exporter.
- **No private-module path exists.** `Platform.Extension` is a build-time seam (`config :platform,
  :extensions`, compiled into the release image). A private module compiled into a customer's image is
  readable by that customer, which defeats "inscrutable". The seam is therefore a network client gated
  by an entitlement, and that already exists: `Platform.Hosting.CloudLink` polls Burrow Cloud with the
  install's link token and `Platform.Hosting.GatewayRoute` holds the answer. The licence rides on that
  link; no second link is built.

## Decision

### Architecture: the method runs at the vendor, the data rests with the customer

- The **curator** runs only in the vendor's infrastructure, never in a customer account. It is
  **stateless**: content in, curated entries out, no content kept.
- **Location** (child) installs push their feed to the **headquarters** (parent) install. Both run in
  the customer's cloud.
- Headquarters stores the raw feed and the rolled-up knowledge base in its own database, and calls the
  curator with a scoped, revocable token per batch.
- **Burrow Cloud** issues the link and the licence over the existing CloudLink.
- Enterprise: the opt-in is a contract and the vendor deploys the installs. Nothing is built on the
  self-serve request or checkout path. The in-app knobs, and headquarters seeing limits as limits, are
  still required.

**Rejected:** keeping the knowledge base at rest with the vendor. It would put customer content in the vendor's
storage, the thing the split exists to avoid.

### Open and private split

| Part | Where | Open? |
|---|---|---|
| Feed format, exclusions, limits, `export_feed` | core | yes |
| Child push, headquarters intake and storage | core | yes |
| Knowledge base store, local search, KB export | core | yes |
| Curator CLIENT (calls a curator, stores what it returns), gated by the link answer | core | yes |
| Link, licence (`rollup` entitlement), `brl_` and `brf_` tokens | Burrow Cloud | no |
| The stateless curator and how it curates | Burrow Cloud | no |

Core holds no curator logic, prompts or merge code.

**Why the licence check is not in core.** The curator refuses an unlicensed token server-side
(`409 rollup_lapsed`). A fork that deletes core's check gains nothing; core's check exists only so
the screens say the right thing.

### Peers and rollup are separate trust models

Peer federation (ADR 0054) is symmetric: two installs exchange signed envelopes after both admins
accept, with no vendor in the path. The rollup is asymmetric: Burrow Cloud issues one-way bearer
tokens to a parent and its children over plain HTTPS, and the parent calls a vendor service. They do
not share code or tables, and nothing in `Platform.Federation.Peers` changes. **A future policy push
from headquarters to its locations uses the rollup link**, not peer envelopes, so a third mechanism
does not appear.

### What this supersedes in draft 0059

Where the draft conflicts with the 2026-12-01 decisions, this record wins: the vendor is in the path
(as a stateless curator), the default is everything up (with limits), and a licence exists (enforced
in Burrow Cloud, not core). None of 0059's protocol additions over 0054 is built.

### The six questions

1. **Push, not a grant.** Children push to headquarters, so exclusions and limits apply before data
   leaves the location. Headquarters sends items to the curator per call; customer content crosses
   the vendor in transit only. The vendor stores no content: no bodies, titles or names, in rows or logs. It keeps
   a metadata log (headquarters and child install ids, item count, bytes, duration, outcome,
   `curator_version`) for 30 days, for billing and debugging; the contract states this. "Everything" in
   feed v1 is org, project and channel-space wiki pages, journal entries, and messages in channel
   spaces. Curator v1 is deterministic and calls no model. For later model-backed curation the
   provider must be under terms that forbid training on and retaining the content; the recommendation
   is a commercial API with zero data retention.
2. **Knobs.** In this slice a location admin sets limits on its own install
   (`Platform.Rollup.Limits`). Limits set by headquarters come later. Every limit travels in the feed
   header with category, set_by and set_at; headquarters shows it as a limit and never its content. A
   limited space's name is never sent. Open for the founder: may a location limit without headquarters'
   consent? Recommendation: yes, always visible to headquarters, with the contract governing.
3. **Always excluded**, whatever the knobs, by an allow-list (a new table is excluded until someone
   adds it): direct and group messages; execution, system, meeting and guest-meeting spaces; meeting
   transcripts; the vault and all credentials; `space/<id>/private/...` notes;
   `org/page/people/<slug>/private.md` and any `readers:`-restricted page; product `burrow/` pages;
   attachments and file bytes; mail and calendar data; user emails and accounts. Core has no private
   channel concept beyond direct messages and groups, so staff-conversation consent is a contract term
   as well as these settings.
4. **Price unit:** per connected location per month, billed to the franchisor. Connected means a
   linked child whose items appeared in at least one curate call that month, read from the metadata
   log; headquarters is not counted. Open: a floor (recommend three locations) and whether model usage
   is included (recommend included). Nothing here creates a price or charges.
5. **Retention, cancel and export.** The vendor holds no content, so cancel deletes nothing of the
   customer's at the vendor: curate calls are refused, tokens are revoked, and the metadata log ages out. The
   knowledge base and raw feed live on headquarters' own install and stay readable and exportable
   there. Raw feed items at headquarters are purged after 90 days (a configuration value); entries stay
   until deleted. Formats: the feed as `burrow-rollup-feed` v1 and the knowledge base as
   `burrow-rollup-kb` v1, both in the format document. Open: on unlink, delete entries drawn only from
   that location? Recommendation: keep, with an admin delete. Residency: content at rest stays in the
   customer's chosen cloud and region; in transit it crosses the curator's region. Recommendation: the
   contract names the transit region, and a region-pinned curator is built when a customer requires it.
6. **First slice:** two throwaway core installs and a development Burrow Cloud on the test host. An
   operator links them with a Burrow Cloud mix task; the child pushes, headquarters calls the
   development curator and shows entries with source links and a coverage line; the headquarters agent
   tool `rollup_search` answers a question with sources.

### New questions from the split

- **Egress:** headquarters needs HTTPS egress to the curator and to Burrow Cloud; children need egress
  to Burrow Cloud and to headquarters. Recommendation: a two-hostname allow-list in the deploy runbook.
- **Curator unreachable:** installs keep working, uncurated batches queue at headquarters, and
  headquarters shows that curation is paused. Limits still remove content at headquarters, because the
  delete runs there.
- **A customer who forbids any content leaving their account** cannot be served today. Say so in
  sales.

### Direction added after the plan

The intent canvas gained three cards after this plan was approved: notable rollups pushed into
headquarters inboxes, what the curator remembers (working memory at the vendor held only in memory for a
run; long memory read from and written back to the customer's own org memory), and DigitalOcean only
for enterprise for now. They refine "stateless" to mean no durable copy of customer content at the vendor,
which this record keeps. They are not built by this task and need their own plan.

## Consequences

- Any install can export its feed in an open format with no licence and no network.
- The feed's exclusion is an allow-list owned at the seam that owns each source:
  `Platform.Chat.rollup_eligible_spaces_query/0` for spaces and `Platform.Org.Wiki.Routing` for wiki
  paths. A new space kind or memory namespace is excluded until someone adds it on purpose.
- An install that is never linked renders and sends nothing new (proved byte-for-byte in stage 3).
- Curation quality work lives in Burrow Cloud and never ships in a customer image.
- Rollup and peer federation stay separate; the policy push down, when built, extends the rollup link.
