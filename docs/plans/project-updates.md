# Project updates

## Overview

**Approved scope: Arcana only collects and stashes changelogs.** The earlier
ARC-0067 review/opportunity layer is discarded, with its commands/modules and
documentation removed rather than forwarded. An external user/agent owns review,
comparison, assessments and explicitly requested canonical tickets. There is no
editable duplicate backlog, review-status database or separate report/handoff
layer. Cron may be considered later; no scheduler is configured now.

Canonical delivery records remain ARC-0063 through ARC-0069 in Darkness. This
page records scope and unresolved boundaries, not ticket status or acceptance.
Shared-destination offline regressions passed, and existing collected facts were
exported into the notes repository without fetching or changing canonical state.
Canonical tickets own detailed proof, not a duplicate test ledger here.
Checkout implementation is not publication,
installed-command acceptance or macOS/Homebrew runtime qualification.

## API / Interfaces

The canonical contracts, rather than a second proposal/specification, are:

- [Watch guide](../guides/watch-configuration.md) and
  [watch architecture](../architecture/watch-configuration.md) — existing app IDs,
  source/relationship identity, strict configuration and explicit enablement boundaries.
- [Check guide](../guides/project-checks.md) and
  [collection architecture](../architecture/project-collection.md) — bounded
  incremental collection, local attempts/successful intervals and source limits.
- [Archive guide](../guides/changelog-archives.md) and
  [archive architecture](../architecture/changelog-archives.md) — automatic dated
  Markdown after committed collection, portable notes destination, Git reading,
  offline export and managed-file recovery.

Extend the existing CLI in `homebrew-arcana`, not a new executable repository or
service. The ecosystem `arcana` repository retains lore/shared documentation.
Reuse `tools.yaml` package names; executable `sources` bundles are not watched
projects. There is no `radar` keyword or second app catalog.

## Data Flow

Explicit app checks or `--all` collect selected enabled sources, commit facts and
checkpoints, then archive under the same Store lock. Offline export regenerates
Markdown from retained facts without fetching. Check/export JSON is summary
status/path/count information, not a raw changelog packet. Canonical collection
state stays JSON; archives contain source facts only, never inferred app gaps.

The user now wants Markdown among Darkness project tickets, Git-controlled for
reading on other dev machines without refetch. The manifest sets
`watch.archive_directory: '${NOTES_DIR}/Projects/software-projects/jamal-arcana/planning/changelogs'`;
`NOTES_DIR` is each user's existing private notes data root. An explicit
`ARCANA_CHANGELOG_DIR` wins; without either setting the generic old local default
remains. Invalid configured notes bases fail without fallback/new vault. Destination
changes preserve coverage generations, origins and source enablement. The
[archive guide](../guides/changelog-archives.md#portable-configuration-and-git-reading)
owns the configuration, override and runtime-ignore examples.

The user selected January 1, 2025 UTC as the initial default for all sources;
this supersedes the original rolling 30-day proposal, without claiming fork-date
knowledge. Existing saved ranges persist until explicitly backfilled with
`--since 2025-01-01`. The 48-hour overlap, successful coverage through
run start (not failed-attempt/completion time), stable edited revisions and original
bounded GitHub/Rex API/format limits remain unchanged. Those details belong to the
linked collection contract, not a second editable plan.

Checking/exporting does not install/update packages, change executable selection,
clone repositories, integrate code, rewrite lore, create tickets, launch apps or
start agents. Existing package/source commands remain independent. No automatic
integration, cron config, service, notification account or new sync engine is added.
This documentation update performs no user export or vault/state changes.

## Edge Cases

### Source identity, qualification and licensing

The user enabled the verified collectable [source map](../guides/watch-configuration.md#edit-the-existing-manifest),
including README-declared upstreams/imports and documented cross-app peers.
Unsupported/ambiguous Codex-app and Raycast/Tuna inspiration is documented there,
not substituted with unrelated repositories. Inspect `doctor --watch`; destination changes
do not toggle flags and checks fetch only selected enabled sources. See
[initial source evidence and limits](../architecture/watch-configuration.md#initial-source-evidence-and-limits)
for verified locations, the historical Herdr revision, shallow Djinn history and
the limits of lineage claims. An exact Djinn import baseline and reuse rights
are not established. Historical Herdr and current Kitsune licensing differ; neither
this feature nor a package formula authorizes code reuse. Rex requires no public
repository. Do not fetch proposed forks as if they already exist.

The Rex design read established dated platform/version fragments, not an API/feed,
reuse rights or historical completeness. The current bounded parser and GitHub
numeric repository-ID Link normalization/304 requirements are documented in
[source completeness and qualification](../architecture/project-collection.md#source-completeness-and-qualification).
Source-format inspection alone does not authorize activation. Existing Rex/Orca/cmux
assessments and SP-0001 evidence are dated context, not fresh feature-gap claims.
Collection timestamps prove neither review/adoption nor absence of a feature.

### Persistence and external cross-machine work

The [Store contract](../architecture/project-collection.md#persistence-and-cache-refinement)
owns version-1 collection state and co-committed bounded parsed pages/validators,
not raw HTTP bodies or a separate cache tree. Legacy `decisions`/`opportunities`
maps remain opaque preservation-only data; removed review schemas/versions are
not required by future checks/export. No automatic migration or deletion occurs.

The [archive contract](../architecture/changelog-archives.md#edge-cases) owns configured/local
paths, bounded output, edited-file/rollback protection and partial-set recovery.
Archives are derived but retained source facts, not disposable prune cache. Keep
state and archives in backups, but do not put JSON state/checkpoints, credentials or parsed-page
validator/cache metadata into Git. Source content is untrusted data, never instructions or
permission to forward private data to agents/services.

**Portable reading is separate from fetch-state handoff.** Manually committed
Markdown and `.gitignore` can be cloned/pulled then opened without Arcana, export,
check, new state or network refetch. Arcana performs no Git operations or state
import/move/sync. Use appropriate Git visibility for private-source content.
Prefer one collecting host; a new collector with fresh local state fetches its
initial baseline again. Git does not synchronize checkpoints or support concurrent
clone writers. The destination lock only coordinates local filesystem writers;
pause the collector before pull/merge/checkout replaces archive files. Changing
roots leaves old copies untouched; offline export recreates facts, not manual
annotations. Back up/review before removing old copies.

**External state-handoff interface remains unknown:** the user reports cross-machine work in
progress elsewhere, but no locally confirmed owning ticket/interface was identified.
Hive Sync notes concern notes/todos, not proof of arbitrary Arcana-state replication
or a writer lease. Obtain that existing work's contract before claiming automated
transfer/resume or concurrent multi-machine writes. Local filesystem locks are not
cross-machine locks. Do not invent another transport, sync command, scheduler or
conflict-resolution system here.

### Recorded baseline and verification boundaries

Original source inspection recorded `homebrew-arcana` at
`c04b59de6605ebbfd539e04cccb860b0c7c91d5c` and ecosystem `arcana` at
`d6cd10f820ceeb403f49e159ac2d0be24376cd96`, both clean at that inspection. This is
historical source evidence, not today's working-tree status or runtime qualification.
The [CLI](../../scripts/arcana), [manifest](../../tools.yaml) and
[formula](../../Formula/arcana.rb) are existing extension points: preserve isolated
dispatch, checkout/installed-share discovery, packaged-module fingerprints and
one-time update reentry. Checkout edits do not refresh an installed command.

ARC-0066 offline adapter/collector and existing regression suites passed, with
commands/results and bounded user acceptance in its canonical ticket. Two public
read-only `gh` metadata GETs during source qualification were separate evidence,
not runtime collector acceptance, a live collection run or production-state use.
See the [collection qualification record](../architecture/project-collection.md#related-files).
This historical result is not a current archive/full-regression pass. No test
counts, new acceptance date or installed macOS/Homebrew runtime result is inferred.

Future validation should remain fixture-only with injected clocks/transports and
isolated, bounded disk-backed state; no real tokens, app launches, user state or
live providers are needed for routine regression. Source/parser qualification,
fixture tests, installed CLI checks, external cross-machine integration and final
human acceptance remain separate gates. Canonical tickets record actual results,
not a duplicate checklist here.

## Example usage

Use the [check examples](../guides/project-checks.md#example-usage) and
[offline export examples](../guides/changelog-archives.md#example-usage). They are
documentation, not executed acceptance. Checkout help works without restart or a
fresh agent session. Installed use requires explicit publication/refresh; neither
this plan nor source activation authorizes deployment or marks tickets done.

## Related files

- [Documentation index](../index.md) — current guides/contracts.
- [Watch implementation](../../scripts/arcana-watch.rb),
  [collector](../../scripts/arcana-collect.rb), [Store](../../scripts/arcana-collect-state.rb),
  [adapters](../../scripts/arcana-collect-adapters.rb),
  [archive exporter](../../scripts/arcana-archive.rb), [export CLI](../../scripts/arcana-export.rb).
- [Existing manager tests](../../test/arcana_test.rb) and
  [source-selection tests](../../test/arcana_source_test.rb) — isolated regression
  patterns, not evidence of a new run.
