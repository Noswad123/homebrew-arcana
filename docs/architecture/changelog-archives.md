# Changelog archive contract

## Overview

Archives render retained collection facts into dated per-app Markdown, including
configured Git-controlled notes destinations for portable reading.
They are derived from canonical version-1 collection state, but retained as source
data rather than disposable cache. Arcana only stashes changelogs: no inferred
feature gaps, model analysis, review/opportunity database, report packet or automatic
tickets. External users/agents own those decisions. See the
[guide](../guides/changelog-archives.md) for commands and recovery.

## API / Interfaces

| Interface | Contract |
| --- | --- |
| `ArcanaArchive.run(argv, manifest_path:)` | `export` targeting, strict options, text or version-1 JSON summary; no fetching. |
| `Destination.resolve(registry:, store:, env:, home:)` | Explicit `ARCANA_CHANGELOG_DIR` > `Registry#archive_directory` > `changelogs` beside `store.path`; returns absolute `root` and `configured` flag. |
| `Exporter.new(registry:, store:, ...)` | Resolves destination before collection fetch; injectable limits may only lower defaults. |
| `Exporter#export(apps:)` | Read/validate, return empty without a lock if no facts; otherwise lock and reread before rendering. |
| `Exporter#write_snapshot(state, apps:)` | Render/preflight/write with caller already holding Store lock; used after collector commits. |
| `Collector#check(apps:, since: nil)` | Separate collection and archive results; archive failure exits 1 without rollback of collection. |

Successful/empty archive results contain `status`, `root`, `files`, `written` and
`unchanged`; file records contain `app`, `date`, `path`, `status`. Export CLI adds
`version: 1` to JSON. These are summaries, not raw JSON changelog packets.
Disabled checks return before destination resolution, state access or archiving and
omit `archive`; raw manifest validation still applies.

`ArcanaWatch.archive_directory!` performs pure lexical validation: normalized
absolute, `~/...` (or `~`), or literal `${NOTES_DIR}/...`, without environment or
filesystem consultation. Registry exposes and serializes the immutable raw value.
The resolver expands only supported prefixes, validates normalized absolute bases,
and requires an existing `NOTES_DIR` directory when used. Invalid/missing configured
bases fail without fallback or vault creation. An explicitly empty override fails.
Doctor validates raw config only, not effective write readiness. Destination edits
affect neither coverage-generation fingerprints nor retained source origins.

## Data Flow

1. Load the watch registry and validate canonical collection state. Requested apps
   must be current registry names or retained relationship app names. Export
   `--all` unions current and retained relationship apps. Reject a changed source
   origin under an existing source ID; use a new ID for a different adapter/origin.
2. Union current and retained app/source relationships, including disabled and
   retired scopes. For each associated source, select **all retained observation
   revisions**, not only the latest run/current revision or today's filter matches.
   Shared facts and their first-collection timestamps remain source-global.
3. Group by app and UTC day of the revision's immutable `collected_at`. Publication,
   update and observation last-poll times do not choose the filename. Stable sorting
   and first-collection time make unchanged polls byte-identical. Same-day additions
   accumulate; later-day revisions preserve earlier-day files.
4. Render identity/origin, evidence URL, title, version, platform/channel,
   published/updated/collected dates, observation/revision IDs and normalized body.
   Metadata escapes HTML/Markdown punctuation and exposes controls visibly. HTTPS
   autolinks encode delimiters/whitespace; body fences exceed any embedded backtick
   run and explicitly label untrusted quoted source text. No source instructions
   are executed, and no raw full HTTP bodies or parsed-page caches are exported.
5. Bound the entire rendered plan, then preflight all destinations before replacing
   files. Acquire the destination lock under the Store lock and repeat full-set
   preflight after acquiring it. Byte-identical files are `unchanged` without
   rewrite/mtime churn. Other files use same-directory private temporary writes,
   flush/fsync and rename.

The unconfigured default layout remains
`${XDG_STATE_HOME:-~/.local/state}/arcana/updates/changelogs/<app-folder>/YYYY-MM-DD.md`.
UTF-8 app-name bytes outside lowercase ASCII letters, digits, `_` and `-` are
percent-encoded (including uppercase, dots and slashes), preserving case-distinct
IDs on case-insensitive filesystems. Encodings over 200 bytes use a reserved literal `~`
prefix, a token-aligned preview of at most 120 bytes, and `-` plus the full app-name
SHA-256 suffix. Ordinary encoding cannot produce `~`, so shortened names cannot
collide with a literal app name. Duplicate destinations are rejected before writes.
Configured roots use the same `<app-folder>/YYYY-MM-DD.md` layout. No output-dir flag exists.

## Edge Cases

### Ownership, replacement and rollback protection

New archive files use `0600`, new directories `0700`. Existing ancestry must pass
the Store's trusted-owner/non-symlink/no-group-or-other-write checks. Existing
archive files must be current-user-owned regular non-symlink files with one hard
link. Configured roots permit read bits (including Git-checkout `0644`), but no
group/other write bits; the unconfigured default still forbids all group/other
permissions. Git normalizes non-executable file mode after checkout. New writes
remain `0600`; unsafe paths fail without force-chmod or deletion. Header/checksum,
manifest and no-fact-loss guards are unchanged.

The versioned `arcana-changelog v2` header binds encoded app folder, UTC day and
SHA-256 checksum of the payload. Its first payload line is an
`arcana-changelog-entries v1` manifest of sorted unique fact IDs, each derived from
`[source, observation ID, revision]`. Lookalike comments in quoted bodies are not
parsed. Unknown/edited files, unsupported/invalid headers or manifests, checksum
mismatches and wrong app/day ownership refuse replacement.
Older file-header versions are refused, not automatically migrated or replaced;
this artifact format is independent of canonical state version 1.

Every existing manifested fact must still occur in the planned replacement.
An older canonical state therefore cannot silently replace an archive with fewer
facts; restore matching state when this guard fires. Empty canonical data does
not delete existing archives, and unplanned files are not pruned. State and
archives should be retained/backed up together, not cleaned as incidental cache.

### Bounds, locking and failure

- Maximum **32 MiB per file**, **64 MiB per planned set**, **10,000 planned files**;
  limits include managed metadata. Fail, never truncate or automatically prune.
- Checks archive after committing final collection state while holding its existing
  Store lock. Standalone nonempty export rereads under that lock; empty export
  creates no files/directories/lock.
- Nonempty writes take `<root>/.arcana-export.lock` **after** the Store lock,
  serializing local writers even with separate Store paths. It must be private,
  user-owned, regular, non-symlink and single-link; acquisition waits at most five
  seconds. Full-set preflight repeats under that lock. First-use directory
  `EEXIST` races revalidate the winning path rather than blindly accepting it.
  These local locks are not a cross-machine or Git-sync lease. Pause collection
  before Git pull/merge/checkout replaces files; Git does not take these locks.
- Full-set rendering/limit/destination preflight precedes replacement. Each target
  is rechecked during write. Files are individually atomic, not a transaction with
  canonical state or all other archives. An interruption or later write error may
  leave a valid partial set; offline export retry heals it from retained facts.
- Collection and archive statuses stay distinct. Archive failure preserves already
  committed facts, successful coverage and correct independent-source progress.
  It still makes check exit 1; retry export without another network poll.

### Legacy state and scope

Root state remains version 1 with `decisions` and `opportunities` as opaque
string-keyed maps. Their legacy values/namespaces/versions are preserved without
interpretation, migration or deletion. Collection fields/root version still
validate, but future checks/export must not depend on removed review schemas or
modules. This documentation update does not touch actual user state.

ARC-0066 collection windows, source identities, bounded GitHub pagination and Rex
format limits are unchanged; [collection](project-collection.md) owns them.
The manifest enables the verified collectable source map;
inspect doctor output rather than assuming all sources are disabled. No cron,
service, notification account, automatic integration or new sync engine is added;
the existing cross-machine work still has an unknown external interface.

## Example usage

See [portable configuration and Git reading](../guides/changelog-archives.md#portable-configuration-and-git-reading)
and [offline export examples](../guides/changelog-archives.md#example-usage).
Git Markdown is readable without Arcana, export or local state; it does not import
checkpoints/caches or resume fetches. A fresh collecting host fetches its initial
baseline again. Prefer one collector; existing cross-machine work owns state
handoff, not this artifact format. Destination changes leave old files untouched;
export recreates facts, not annotations. Back up/review before removing old copies.
Offline regressions and a real offline export to the notes repository passed;
canonical tickets own detailed proof. No installed runtime acceptance is inferred.

## Related files

- [Archive exporter](../../scripts/arcana-archive.rb) and [CLI](../../scripts/arcana-export.rb).
- [Destination resolver](../../scripts/arcana-archive-destination.rb) — effective root and portable bases.
- [Collector](../../scripts/arcana-collect.rb), [Store](../../scripts/arcana-collect-state.rb),
  [dispatch](../../scripts/arcana).
- [Watch identity contract](watch-configuration.md), [collection contract](project-collection.md),
  [scope and qualification plan](../plans/project-updates.md).
