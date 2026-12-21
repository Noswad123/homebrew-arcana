# Check upstream and peer projects

## Overview

ARC-0066 implements bounded collection and last-run tracking in this checkout.
Checks collect enabled upstream/peer release sources into private local state;
they do not install/update packages, change executable selections, launch apps,
clone repositories, create tickets, run agents, or make review/adoption decisions.
After collection commits, active checks automatically write dated
[changelog archives](changelog-archives.md). Review, analysis and tickets belong
to an external user/agent; no review/opportunity/report layer or scheduler is provided.

Inspect `doctor --watch` and the [source map](watch-configuration.md#edit-the-existing-manifest)
for current enabled relationships. OpenCode/Superfile and the documented
cross-app peer relationships are enabled at the user's request.
Only sources referenced by enabled relationships selected for a check contact the
network. Destination changes do not toggle flags. Further activation is an explicit user-reviewed edit of the existing
relationship's `enabled` flag, not a consequence of validation or installation.
Review source scope and coverage limits before authorizing that edit.

## API / Interfaces

From the checkout root:

```text
./scripts/arcana check <app>... | --all [--since YYYY-MM-DD|RFC3339] [--format text|json]
```

- Supply exact manifest app names or `--all`, never both. Aliases such as `ygg`
  do not replace `yggdrasil`. Installation and platform availability do not filter
  the requested apps; `--all` selects apps with enabled watch relationships.
- At most 20 distinct enabled sources may be checked per invocation. A shared
  source is fetched once for the requested apps.
- `--format text` is the default. JSON is a version-1 run **summary**, containing
  overall/app/source statuses, timestamps, source bounds, coverage notes and
  `new`/`changed`/`unchanged`/`undated` counts on successful sources. It is not a
  raw changelog packet and does not emit observation bodies. A separate `archive`
  result reports archive status, paths and written/unchanged counts (or failure).
  Disabled checks return before archiving and have no `archive` result.
- Exit 0 means success or a disabled no-op; 1 means collection/state failure,
  including partial collection, or archive failure; 2 means invalid invocation/configuration.
  Diagnostics go to stderr, not mixed into JSON stdout.
- `ARCANA_TOOLS_YAML` selects an alternate complete manifest, as with
  [watch validation](watch-configuration.md). There is no check dry-run option;
  use `doctor --watch` for read-only configuration validation.

An installed `arcana` gains this implementation only after explicit publication
and refresh of the command and packaged modules. Editing the checkout does not
refresh an installation. Checkout use needs no app restart or fresh agent session;
installed CLI, macOS and Homebrew runtime acceptance are not established here.

## Data Flow

1. Validate the manifest and targets. With no selected enabled relationships,
   return `disabled` without network access, state reads/writes, directories or a lock.
2. Resolve the archive destination before fetching or locking state. Invalid
   configured paths/bases fail without network access; `${NOTES_DIR}` must name
   an existing normalized absolute directory. Doctor validates raw spelling only.
   Then lock local state, check stored identities, and capture run start. A new
   relationship/coverage generation defaults to **January 1, 2025 UTC**, inclusive,
   unless given an explicit `--since`. This is a conservative collection boundary,
   not a detected fork date or proof that a feature is missing. Date-only input means inclusive midnight UTC;
   RFC3339 input requires a timezone and accepts up to six fractional digits.
3. Collect each shared source for the oldest required interval, then commit its
   observations/revisions and successful coverage together. Checkpoints end at
   **run start**, not completion. Subsequent checks overlap contiguous coverage by
   **48 hours**, without moving before the relationship's required lower bound.
4. Record source attempts independently. An app becomes fully successful only
   when every selected enabled relationship succeeds and has contiguous coverage
   from its own required lower bound through run start. Partial/failed checks
   preserve its previous fully successful date; successful independent sources
   retain their progress.
5. After final collection state is committed, render all retained revisions for
   requested apps under the same Store lock. Collection `status` and `archive.status`
   are separate: archive failure exits 1 without undoing facts or coverage. Retry
    with offline `./scripts/arcana export` rather than fetching again solely to archive.

Destination precedence is explicit `ARCANA_CHANGELOG_DIR`, then
`watch.archive_directory`, then the original XDG-local default only if neither is
configured. Changing it does not reset coverage or source origins. See the
[archive guide](changelog-archives.md) for portable configuration, Git read-only
sharing and destination-lock safety. Reading committed Markdown on another dev
machine needs no Arcana/check/export/local state. Git does not transfer checkpoints:
a fresh collecting host fetches an initial baseline again. Prefer one collecting
host and pause it before pull/merge/checkout replaces archive files.

### Existing collectors and the January 2025 default

Saved `required_from` ranges are preserved, including an older rolling-window
baseline or an explicit initial override. A new default does not silently rewrite
them. To extend an existing collecting host to January 2025, run this **once**:

```bash
./scripts/arcana check --all --since 2025-01-01
```

This command fetches enabled sources and saves state/archives; it is not a dry run.
After success, ordinary checks resume from saved successful coverage with the
48-hour overlap, rather than restarting in January on every poll. A failed
backfill keeps the earlier requirement for retry without discarding old success,
observations or files. Earlier/later explicit initial `--since` choices still
persist. No fork-history detection or feature comparison is performed.

The boundary uses available source publication/update dates; an older release
edited after the boundary and undated entries can still be retained. Archive
filenames continue to use UTC collection day, not the baseline or publication date.

## Edge Cases

- An earlier `--since` requests backfill and extends the required lower bound.
  A later value that skips uncovered history, or a future value, is rejected for active checks.
  Failed backfills remain required and are retried; a newer high-water mark alone
  cannot hide a hole. Filter changes get a new coverage generation/baseline.
- Source adapter/origin changes require a new source ID; changing a relationship's
  app/source identity requires a new relationship ID. Active checks enforce these
  rules against existing state, including retained retired identities. Stateless
  `doctor --watch` and disabled no-ops do not prove historical compatibility.
- Undated entries with valid identities are retained with a coverage note;
  malformed dates/structure and exhausted limits fail the source, not report
  “no changes.” GitHub enumerates every release page without assuming date order;
  Rex covers only its single public HTML view. Unknown backdated entries/edits
  outside retained history may need explicit reconciliation/backfill.
- Old observation revisions, decisions and opportunities are preserved. Checks
  do not mark anything reviewed, dismissed, accepted or adopted. Source content
  is untrusted data, not instructions. Public/private evidence is not automatically
  sent to an agent or another service.
- Store validates collection state version/structure, but legacy `decisions` and
  `opportunities` maps are opaque preservation-only data. No old review schema or
  nested version is interpreted, required, migrated or deleted by checks/export.

State lives at `${XDG_STATE_HOME:-~/.local/state}/arcana/updates/state.json`,
separate from executable selections. An override must be normalized and absolute
(no literal `~`, relative components or trailing slash). State/lock files are
created private (`0600`), new directories `0700`. Unsafe ownership, writable
directory ancestry or symlinks are refused, not repaired by force-chmod. Local
lock contention waits at most five seconds; retry after the other writer exits.
Malformed/unsupported or oversized state fails closed. There is no automatic
pruning; the 64 MiB cap preserves the last committed snapshot on failure.

Bounded parsed page snapshots and HTTP validators are co-committed in source
state to bind 304 responses to a real baseline. No raw full HTTP bodies or separate
XDG cache tree are persisted. Do not blindly sync credentials or cache metadata
through existing cross-machine work: no sync engine or remote lock was added.
See the [architecture](../architecture/project-collection.md) for limits and
storage guarantees. Optional `GITHUB_TOKEN` comes only from the environment and
is sent only to `api.github.com`, never logged or stored.

## Example usage

These are documentation examples, not executed acceptance checks. Inspect flags
first: with the current manifest, `check --all` fetches configured enabled sources;
it is **not** a disabled no-op and requires a valid archive destination/base.

```bash
./scripts/arcana doctor --watch --format json
./scripts/arcana check --all --format json
```

With authorized enabled sources, a user could request:

```bash
./scripts/arcana check kitsune djinn
./scripts/arcana check kitsune --since 2026-12-01 --format json
```

The latter date must be no later than run start and must not skip an existing
uncovered interval. Neither example authorizes changing flags or deployment.

## Related files

- [Watch configuration guide](watch-configuration.md) and
  [schema](../architecture/watch-configuration.md).
- [Collection architecture](../architecture/project-collection.md) — adapter,
  state and completeness contracts.
- [Changelog archives](changelog-archives.md) — output, offline retry and recovery.
- [Project-updates plan](../plans/project-updates.md) — scope and separate
  validation/activation gates.
- [Collector](../../scripts/arcana-collect.rb),
  [state store](../../scripts/arcana-collect-state.rb),
  [adapters](../../scripts/arcana-collect-adapters.rb).
