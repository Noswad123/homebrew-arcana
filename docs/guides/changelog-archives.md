# Changelog archives

## Overview

Arcana stashes upstream/peer changelog facts as private local Markdown. Active
[checks](project-checks.md) automatically archive after committing facts and
checkpoints. `export` regenerates Markdown from stored facts **offline**: no
network, app execution, analysis, review decisions, opportunities or tickets.
An external user/agent owns interpretation and any explicitly requested tickets.
No cron configuration, service, notifications or scheduler is added.

All initial sources remain disabled pending separate explicit user review.
Disabled checks write nothing, even if earlier facts exist; use export to render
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

Output is fixed beneath collection state:

```text
${XDG_STATE_HOME:-~/.local/state}/arcana/updates/changelogs/<app-folder>/YYYY-MM-DD.md
```

App folders are percent-encoded, with a prefix plus SHA-256 suffix for long names,
not arbitrary paths. Use summary paths to locate files. New files are `0600` and
new directories `0700`; unsafe existing permissions/paths are refused, not repaired.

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
  archives. Nonempty export rereads under the same Store lock used by checks.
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
There is no automatic deletion or forced permission change. Local locks do not
provide cross-machine writer coordination; no new sync engine is supplied.

## Example usage

Documentation examples only; these have not been executed as acceptance checks:

```bash
./scripts/arcana export kitsune djinn
./scripts/arcana export --all --format json
./scripts/arcana export --help
```

With no retained facts, export is empty. It neither enables sources nor fetches
them. Checkout code/help needs no restart or fresh agent session. Installed use
requires explicit publication and refresh of Arcana and its packaged modules;
checkout edits alone do not update an installed command. Archive tests and full
regression passed offline; canonical tickets record verification and acceptance.

## Related files

- [Archive architecture](../architecture/changelog-archives.md) — rendering and write invariants.
- [Project checks](project-checks.md) and [collection architecture](../architecture/project-collection.md).
- [Watch configuration](watch-configuration.md) — separate activation boundary.
- [Exporter](../../scripts/arcana-archive.rb), [export CLI](../../scripts/arcana-export.rb),
  [Store](../../scripts/arcana-collect-state.rb) and [dispatch](../../scripts/arcana).
