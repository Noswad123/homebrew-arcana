# Changelog archives

## Overview

Arcana stashes upstream/peer changelog facts as dated Markdown. Active
[checks](project-checks.md) automatically archive after committing facts and
checkpoints. `export` regenerates Markdown from stored facts **offline**: no
network, app execution, analysis, review decisions, opportunities or tickets.
An external user/agent owns interpretation and any explicitly requested tickets.
No cron configuration, service, notifications or scheduler is added.

The manifest enables the verified collectable [source map](watch-configuration.md#edit-the-existing-manifest).
Inspect `doctor --watch` for current flags; changing the archive
destination does not enable or disable sources. Disabled checks write nothing,
even if earlier facts exist; use export to render
retained facts without enabling or fetching sources.

## API / Interfaces

From the checkout root:

```text
./scripts/arcana export <app>... | --all [--format text|json]
```

- Supply exact current app names or retained app names from stored relationships,
  or `--all`, never both. Export `--all` includes current and retained relationship
  apps, including disabled/retired scopes; it is not check's enabled-only selection.
- Text is the default. JSON is a version-1 **summary**, not a raw JSON changelog
  packet: `status` (`success` or `empty`), `root`, `files` (app/date/path/status),
  `written` and `unchanged`. File status is `written` or `unchanged`.
- Exit 0 means successful export, including empty output; 1 means archive/state
  failure; 2 means invalid invocation/configuration. Diagnostics use stderr.
- `ARCANA_TOOLS_YAML` selects a complete alternate manifest. `XDG_STATE_HOME` must
  be normalized and absolute. There is no output-directory or force option.

Destination precedence (an explicitly empty override is invalid, not absent):

1. `ARCANA_CHANGELOG_DIR` for this invocation.
2. `watch.archive_directory` in the manifest.
3. Without either, the original local default beneath collection state:

```text
${XDG_STATE_HOME:-~/.local/state}/arcana/updates/changelogs/<app-folder>/YYYY-MM-DD.md
```

Configured roots accept normalized absolute paths, `~/...` (also bare `~`), or
the literal `${NOTES_DIR}/...` prefix only. Relative paths, `.`/`..`, repeated or
trailing slashes, other variables and shell substitution are rejected. `${NOTES_DIR}`
must resolve to an existing normalized absolute notes directory. Unset/missing or
invalid configured bases fail: no silent local fallback or new notes vault.
`doctor --watch` validates only the raw configuration spelling, not environment
values or destination existence/safety. Active checks resolve the destination
before fetching; disabled checks do not resolve it or create files (the manifest
still undergoes lexical validation).

App folders beneath the selected root are percent-encoded, with a prefix plus
SHA-256 suffix for long names, not arbitrary paths. Use summary paths to locate
files. New files are `0600` and
new directories `0700`. Configured destinations accept current-user-owned regular
single-link Markdown files checked out as `0644`, but never group/world-write bits
or symlinks. The unconfigured local default retains private-file requirements.
Git normalizes non-executable file mode after checkout; no force-chmod is performed.

### Portable configuration and Git reading

The existing manifest uses this root (retain its projects, relationships and flags):

```yaml
watch:
  version: 1
  archive_directory: '${NOTES_DIR}/Projects/software-projects/jamal-arcana/planning/changelogs'
  # Keep the existing projects and relationships here.
```

`NOTES_DIR` is the user's private notes data root, not a fixed home directory or
username. The suffix names the actual Darkness project planning area alongside
its tickets; it does not create a new ticket/review engine. Each dev machine can
use its own existing notes checkout/root.

Manually commit Markdown and the appropriate `.gitignore` in that repository.
After cloning/pulling existing files on another machine, simply open them: reading
needs **no Arcana installation, check, export, new local state or refetch**.
Arcana never runs Git add/commit/push/pull. Private-source content requires
appropriate repository visibility; do not commit JSON state, checkpoints, parsed
caches, credentials/tokens or locks. There is no Git state import/move/sync.

Ignore runtime artifacts. If `.gitignore` is at the archive root, use:

```gitignore
/.arcana-export.lock
**/.arcana-changelog-*.tmp
```

If it is at the notes repository root, anchor the lock to the archive directory
(for this configuration, `/Projects/software-projects/jamal-arcana/planning/changelogs/.arcana-export.lock`);
the temporary-file pattern remains the same. The user-reported notes-folder
configuration already ignores its root lock and these temporary files; other configured repositories
must ignore the corresponding exact runtime artifacts themselves.

Use a **single collecting host**. Git shares readable facts, not fetch checkpoints
or a cross-machine lease. If machine B independently collects with fresh local
state, it fetches an initial baseline again; Git Markdown does not resume A's
coverage. Existing cross-machine work still owns fetch-state handoff. Concurrent
Git-clone writers are not supported. Pause the collector before pull/merge/checkout
or any operation that replaces archive files; Git does not honor Arcana's lock.

## Data Flow

Each file is cumulative for one app and UTC **first-collection day of each
revision**, not its publication date or latest poll date. Every retained revision
for that day is included. Unchanged polls produce identical Markdown without
extra files or mtime churn. A changed revision first collected on a later day
creates that day's file while preserving the earlier file.

Collection times and facts are source-global. Shared-source facts are available
to each associated app from current or retained relationships; export does not
re-filter those retained facts by today's channel/platform/enabled preferences.
It does not imply that each app separately fetched or reviewed the source.

Files contain source identity/origin, evidence links, title, version/platform/channel,
published/updated dates, collected time, observation/revision IDs and normalized
body only. Bodies are explicitly labeled **untrusted quoted source data** and
fenced; metadata is HTML/Markdown-escaped and HTTPS links remain readable.
No raw HTTP body cache is exported. State JSON remains canonical for collection.

## Edge Cases

- Check JSON separates collection `status` from `archive.status`. Archive failure
  exits 1 but preserves correct committed facts/checkpoints. Retry export offline.
- Empty export creates no files, directories or lock, and never deletes existing
  archives. Nonempty export rereads under the same Store lock used by checks,
  then takes `<root>/.arcana-export.lock` to serialize writers with different
  local state paths targeting the same root; this is local coordination only.
- Managed headers, payload checksums and fact-ID manifests protect existing files.
  Unknown, manually edited, wrong-app/day, unsafe or unsupported files are refused,
  not overwritten. Keep personal annotations outside managed files.
- If an existing archive has facts missing from the planned replacement, export
  refuses it: restore the corresponding canonical state rather than forcing a
  replacement from an older snapshot. Preserve both state and archives in backups.
- Limits are 32 MiB per file, 64 MiB per planned set and 10,000 planned files.
  Exceeding them fails without truncation or automatic pruning/deletion.
- The whole set is preflighted before replacements, but each file is individually
  atomic. Failure/interruption may leave a valid partial set; retry export after
  resolving the problem. This is not an all-files/state transaction.
- Legacy `decisions`/`opportunities` maps are preserved opaquely, not rendered or
  interpreted. Removed review commands/modules are not required for export.

Archives are derived but retained source-fact data, **not disposable prune cache**.
Changing the destination leaves old local files untouched and does not reset
coverage generations or source origins. Offline export recreates canonical facts
at the new target, not manual annotations. Back up/review old copies before any
manual deletion; no cleanup/move is automatic.
There is no automatic deletion or forced permission change. Local locks do not
provide cross-machine writer coordination; no new sync engine is supplied.

## Example usage

Documentation examples only; these have not been executed as acceptance checks:

```bash
./scripts/arcana export kitsune djinn
./scripts/arcana export --all --format json
./scripts/arcana export --help
# One-invocation destination override; uses the existing NOTES_DIR base:
ARCANA_CHANGELOG_DIR='${NOTES_DIR}/Projects/software-projects/jamal-arcana/planning/changelogs' ./scripts/arcana export kitsune --format json
```

With no retained facts, export is empty. It neither enables sources nor fetches
them. Checkout code/help needs no restart or fresh agent session. Installed use
requires explicit publication and refresh of Arcana and its packaged modules;
checkout edits alone do not update an installed command. Offline shared-destination
and regression checks passed; an offline export reused existing facts without
changing canonical state or old local archives. Detailed proof stays
in canonical tickets, not a duplicate test ledger here.

## Related files

- [Archive architecture](../architecture/changelog-archives.md) — rendering and write invariants.
- [Project checks](project-checks.md) and [collection architecture](../architecture/project-collection.md).
- [Watch configuration](watch-configuration.md) — separate activation boundary.
- [Exporter](../../scripts/arcana-archive.rb), [export CLI](../../scripts/arcana-export.rb),
  [destination resolver](../../scripts/arcana-archive-destination.rb),
  [Store](../../scripts/arcana-collect-state.rb) and [dispatch](../../scripts/arcana).
