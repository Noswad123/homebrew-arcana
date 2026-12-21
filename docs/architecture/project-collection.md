# Project collection

## Overview

ARC-0066 adds local collection/last-run state to the ARC-0065
[watch schema](watch-configuration.md). This describes the current checkout, not
an installed deployment or completion of the integrated project-updates outcome. See the
[check guide](../guides/project-checks.md) for invocation and activation boundaries.
[Changelog archives](changelog-archives.md) are automatically derived after active
checks commit. Arcana only stashes source facts; external users/agents own review,
analysis and tickets. There is no review/opportunity/report layer or scheduler.

## API / Interfaces

| Component | Contract |
| --- | --- |
| `ArcanaCollect.run(argv, manifest_path:)` | Strict watch loading, target/options validation, text or version-1 JSON summary and exit status. |
| `Collector#check(apps:, since: nil)` | Exact registry app IDs; enabled relationships grouped by source; maximum 20 sources. Injected store, adapters, clock and optional archiver support offline fixtures. |
| `Store#locked`, `#read`, `#write` | Version-1 JSON validation, local single-writer lock, atomic snapshot replacement. |
| `Adapters#collect(project, retain_from:, known_ids: [], cached_pages: {})` | Returns normalized `entries`, bounded parsed `pages` and coverage `notes`; failure is not an empty successful result. |
| `Transport#get(url, headers: {})` | Bounded HTTPS GETs to approved source endpoints; optional conditional validators. |

Normalized entries contain `external_id`, `url`, `title`, `body`, `published_at`,
`updated_at`, `version`, `platform`, `prerelease`. Observation identity is
`source_id:external_id`; a deterministic normalized-content fingerprint identifies
a revision, not a review decision. UTC timestamps use exactly six fractional
digits (`YYYY-MM-DDTHH:MM:SS.ffffffZ`). Missing dates are explicit; malformed dates
fail validation. The check JSON contains statuses/bounds/notes/counts, not an
raw changelog packet or observation bodies. Active results include a separate
`archive` status/path/count summary; archive failure causes exit 1 even if the
collection `status` is successful. Disabled results omit `archive`.

## Data Flow

1. Validate configuration/targets before collection. No enabled selected
    relationships means a disabled no-op without state access, files or network.
   Raw path validation still applies, but disabled checks never resolve the
   archive destination. Active checks construct the exporter and resolve its
   destination before locking state/fetching; invalid configured bases fail then.
   Doctor only validates raw config, not environment or filesystem readiness.
2. Under the feature lock, capture run start, validate clock chronology and compare
   all configured origins/relationship identities with retained state. A changed
   adapter/location requires a new source ID; a changed relationship app/source
   requires a new relationship ID. Retired records remain available for checks.
3. Prepare each relationship's coverage generation (`Registry#coverage_generation`)
   and its own `required_from`. New generations start at explicit `--since` or at
   `2025-01-01T00:00:00.000000Z`, inclusive. Existing saved lower bounds are not
   replaced by the new default; an explicit earlier `--since` extends them.
   Channels/platforms affect the generation; enabled flag,
   type, rationale, interests and archive destination do not. App generation fingerprints its enabled
   relationship/generation set.
4. Find contiguous coverage starting at `required_from`, not the latest interval's
   end. Routine collection starts 48 hours before that contiguous boundary, bounded
   by `required_from`. Explicit earlier backfill lowers the requirement; a `--since`
   beyond the contiguous boundary is rejected. Persist the lowered requirement
   before source work, so failed backfills retry rather than disappearing.
5. Fetch a source once using the earliest required bound among requested members.
   Retain known IDs for revision comparison. Ingest channel/platform matches within
   the window (or undated), plus already-known entries; entries dated after run
   start are deferred to a later check. Retain previous revisions and first/last
   collection times. Collection leaves decisions/opportunities unchanged.
6. After every required page validates, atomically commit observations/revisions,
   source/relationship intervals through **run start**, page snapshots/validators,
   notes and source success. Source failures record a sanitized attempt and do not
   advance that source's success; independent sources continue. A state failure
   stops the operation with the last committed snapshot intact.
7. App attempts distinguish `success`, `partial` and `failed`. Full success requires
   all member sources to succeed and contiguous coverage of each current
   generation's required interval through run start. Only full success advances
    `successful_at`/`successful_generation`; a newer attempt does not erase them.
8. After committing final state, call `Exporter#write_snapshot` under the same
   Store lock. Archive failure does not roll back committed collection progress;
   standalone offline export can retry. Archive files are not a transaction with
   state or with each other; see the [archive contract](changelog-archives.md).

### Source completeness and qualification

**GitHub releases:** REST `/repos/owner/repo/releases?per_page=100&page=N` enumerates
all pages; no date-order, release-ID-order or page-one completeness assumption.
Drafts are skipped; relationship channels filter stable/prerelease ingestion.
Release evidence URLs are constrained to the configured repository. Owner/repo
case is folded, but tag case is preserved. Numeric
`/repositories/ID/releases` Link URLs are normalized back to the configured named
namespace using only the validated page query; the collector never switches to
requesting the numeric namespace. This accommodates the actual public metadata
shape observed during qualification, not arbitrary alternate endpoints.

A 304 requires conditional headers and a complete matching parsed baseline. For
GitHub, the **current response's Link header** must establish pagination; if it is
absent, refetch unconditionally. Never infer a terminal page from an old cached
`next: null`, or reuse an old chain as proof of current membership. Cycles, escaped
namespaces, ambiguous links and resource exhaustion fail coverage.

**Rex:** only `https://www.superlogical.com/rex/changelog`, parsed as the strict
server-rendered `ol.releases` / `li.release` subtree. Each release requires its
platform/version fragment ID, `p.when > time` node (using `datetime` when present),
heading anchor and `div.notes.devlog-prose` text. Missing dates are retained as undated; malformed
ones fail. No script/hydration evaluation, generic body extraction, feed,
repository or pagination is assumed. The single HTML view is the coverage limit;
empty/changed structure or pagination indicators fail rather than return “no changes.”

Both adapters retain undated entries with a note and compare known revisions.
Unknown backdated entries or edits outside retained history are not guaranteed;
explicit backfill/reconciliation may be needed. Format qualification is specific
to these sources, not a generic crawler guarantee.

### Persistence and cache refinement

The only state document is:

```text
${XDG_STATE_HOME:-~/.local/state}/arcana/updates/state.json
```

Version 1 contains `origins`, `sources`, `relationships`, `apps`, `observations`,
`decisions` and `opportunities`. The latter two maps are preserved, not mutated by
checks or export. Their contents, including any legacy review namespaces and
nested versions, remain opaque: no interpretation, migration, deletion or old
review-schema dependency. The root version and collection fields still validate;
the two legacy fields must remain string-keyed maps. Review modules/commands are removed.
Source records hold attempts,
successful dates, intervals, `cache_from`, parsed `pages` and notes; relationship
coverage holds independent required lower bounds and intervals per generation.

**Refinement of the original plan:** bounded parsed HTTP page snapshots and their
ETag/Last-Modified validators are co-committed **inside source state**, alongside
evidence and coverage. Independent XDG cache files could otherwise certify a 304
without its actual durable baseline. Pages include normalized retained entries
and next-link metadata, not raw full HTTP bodies. They are disposable and may be
cleared/refetched; missing/invalid chains refetch without validators, and an older
requested baseline bypasses insufficient cached history. No separate cache tree
is created. Do not blindly sync these cache fields or credentials through existing
cross-machine work; durable-state integration still needs an explicit contract.

## Edge Cases

### Storage and concurrency

- Paths must be normalized and absolute. Existing directory ancestry must be
  non-symlink directories owned by the current user or root, with no group/other
  write bits. State/lock must be private user-owned regular non-symlink files.
  New directories use `0700`, new state/lock files `0600`; unsafe existing paths
  fail instead of force-chmod repair.
- `write.lock` beside state uses a local advisory exclusive lock, waiting at most
  five seconds. The lock covers collection, state writes and automatic archives;
   standalone export rereads under that lock when it has data. Nonempty archive
   writes then take `<archive-root>/.arcana-export.lock` and repeat preflight,
   protecting one destination from local writers with separate Store paths. See
   [archive locking](changelog-archives.md#bounds-locking-and-failure). Neither
   lock is a remote/Git lease; pause the collector before Git replaces archives.
   No synchronization engine or multi-machine concurrency protection is added.
- Same-directory temporary write, flush/fsync and rename replace one snapshot.
  Observations/revisions, successful coverage and parsed pages commit together;
  attempts may already have committed when later work fails.
- Duplicate JSON keys, unsupported versions, malformed state and clock regression
  fail closed. Read/write cap is **64 MiB**; overflow preserves the last committed
  snapshot and prunes nothing. No automatic retention/pruning policy is added.

### Network and trust limits

Per source: **50 requests including retry/refetch**, **50 pages**, **4 MiB per
response**, **32 MiB total**, **120-second deadline**, **5-second connect** and
**10-second read** timeouts (bounded by remaining deadline). One retry is allowed
for 429, 5xx or rate-exhausted 403; `Retry-After` may delay at most two seconds,
otherwise fail. Retries still consume the request/byte/time budgets.

No redirects, ambient proxies, subprocess fetchers, cookies or arbitrary/unsafe
hosts are accepted. `GITHUB_TOKEN` is environment-only and sent only to
`api.github.com`; it is not written to state or diagnostics. Transport/source
errors are sanitized rather than echoing response text or credential-bearing
exceptions. Public/private source content is untrusted data, not instructions,
and is not automatically forwarded to agents/services. Checking does not change
package installs, selections, lore, tickets or review intent.

## Example usage

See the [guide's checkout examples](../guides/project-checks.md#example-usage).
Inspect `doctor --watch` for current flags; only selected enabled sources fetch.
Inspect doctor output; changing destinations does not change source enablement.
Installed use requires publication and explicit
refresh, not merely editing this checkout.

## Related files

- [CLI dispatch](../../scripts/arcana), [collector](../../scripts/arcana-collect.rb),
  [store](../../scripts/arcana-collect-state.rb),
  [adapters/transport](../../scripts/arcana-collect-adapters.rb).
- [Registry](../../scripts/arcana-watch.rb), [manifest](../../tools.yaml),
  [packaging declaration](../../Formula/arcana.rb).
- [Collector fixtures](../../test/arcana_collect_test.rb) and
  [adapter fixtures](../../test/arcana_collect_adapters_test.rb) — offline routine
  validation, not evidence of current runtime acceptance.
- [Archive architecture](changelog-archives.md) — retained Markdown and offline export.
- [Project-updates plan](../plans/project-updates.md) — scope, recorded baseline
  revisions and validation gates. Two public read-only `gh` metadata
  GETs during qualification were separately recorded; they were not runtime
  collector acceptance, a live collection run or local production-state use.
  Offline fixtures and regression suites cover the implemented collection behavior,
  including persisted 304 baselines and failed-backfill recovery; canonical ticket
  ARC-0066 records the commands/results. Shared-destination offline regressions and
  an offline notes-repository export also passed; ARC-0068 records that follow-up.
  No macOS/Homebrew runtime verification is claimed.
