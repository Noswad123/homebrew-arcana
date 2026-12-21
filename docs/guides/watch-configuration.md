# Configure watched projects

The current checkout supports external project/relationship metadata and read-only
validation. ARC-0066 also implements bounded collection and last-run tracking via
[project checks](project-checks.md), which automatically write local
[changelog archives](changelog-archives.md) after collection commits. Offline
export regenerates archives from stored facts; review and tickets belong to an
external user/agent, not Arcana. See the [scope plan](../plans/project-updates.md).
This page's `doctor --watch` commands remain read-only.

## Validate configuration

From this checkout:

```bash
./scripts/arcana doctor --watch
./scripts/arcana doctor --watch --format json
./scripts/arcana doctor --watch --help
```

The text output lists sources and relationships, including disabled entries. JSON
contains the normalized versioned registry without progress lines on stdout.
Neither format invokes Homebrew/apps/network, reads selection state, creates a
cache/lock, or changes any file. Configuration errors exit 2; manifest I/O or
module-loading failures exit 1; valid configuration exits 0. Help does not read
the manifest. Unknown options and abbreviations are rejected.

An installed `arcana` gains this mode only after the updated code/formula is
published and explicitly refreshed. Editing this checkout does not update an
installed manager. No refresh, installation, running-app restart or fresh agent
session is needed to validate the checkout with `./scripts/arcana`.

`arcana doctor` without `--watch` retains its existing package/install diagnostics.
`install`, `update`, `self-update`, `list` and `source` do not interpret watch
configuration or activate collection. There is no additional feature keyword in
the command path.

## Edit the existing manifest

Add `watch` alongside `formulae`, `casks` and `optional` in `tools.yaml`; do not
replace or copy those app records. The current collectable source map is:

| App | Upstream/import sources | Peer/inspiration sources |
| --- | --- | --- |
| Kitsune | Herdr | Rex, Orca, cmux |
| Djinn | OpenCode, for its embedded UI | Rex, Orca, cmux |
| Coven | None established | Rex, Orca, cmux |
| Yggdrasil | None established | Lazygit (planned incorporation), Orca (setup/worktree research) |
| Wyrm | Superfile (README-declared fork) | None established |

All 14 relationships above are enabled at the user's request. They reference
seven external projects; each source is fetched once per check, even when it
informs several apps. A peer edge is not code ancestry or a feature-gap claim.
The Orca/cmux and Rex mappings reuse existing authored ecosystem assessments;
they do not restore Kitsune's retired agent-management responsibilities.
Inspect `doctor --watch` for current flags.
It never fetches, even for enabled relationships. A separate `check` fetches only
selected enabled sources. Archive destination configuration does not toggle flags.
Any further activation is a separate explicit user-reviewed edit after reviewing the
[collection scope and limits](../architecture/project-collection.md). Source-format
qualification does not establish runtime acceptance or authorize activation.

### Known inspiration not yet collectable

| App | Source | Why it is not enabled in the collector |
| --- | --- | --- |
| Numen | Codex app's pet feature | A documented inspiration, but the current adapters do not cover that app's changelog. The Codex CLI repository is not a substitute for the native app. |
| Wisp | Raycast | A README comparison/inspiration; its app changelog is not handled by the current GitHub-release/Rex-specific adapters. |
| Wisp | Tuna | The README names it but does not identify an exact repository/product URL; do not guess a same-name project. |

These are explicit coverage gaps, not silently substituted repositories or broken
active sources. No adapter expansion is implied by this configuration change.
MindWeaver/its native shell, Waystone and Arcana have no additional documented
external upstream/peer source established in this pass. Internal integrations and
optional dependencies such as Neovim, Kitty and AeroSpace are not ancestry.
`interests` remains passive external-comparison context, not a keyword filter.

A minimal standalone watch section looks like this (merge it with your actual
package manifest, or edit the existing entries rather than duplicating them):

```yaml
watch:
  version: 1
  archive_directory: '${NOTES_DIR}/Projects/software-projects/jamal-arcana/planning/changelogs'
  projects:
    - id: rex
      adapter: rex-changelog
      url: https://www.superlogical.com/rex/changelog
  relationships:
    - id: kitsune-rex
      app: kitsune
      source: rex
      type: peer
      rationale: Compare terminal capabilities before deciding whether they fit Kitsune.
      enabled: false
      interests: [automation, recovery]
      channels: [stable, prerelease]
      platforms: [server, mac, ios, windows]
```

`app` is an existing package **`name`**, such as `mw` or `yggdrasil`, not its
command (`ygg`), display name or planning-ticket slug. Required and optional
formulae/casks can be referenced, regardless of installation or current platform.
One external project can have several app relationships with independent reasons
and preferences. One app/project pair has one relationship; edit it rather than
adding another row for a different relationship type.

Use `upstream` for maintenance lineage and `peer` for inspiration/comparison.
`interests` are review context, not automatic relevance or collection filters.
`channels` defaults to both stable and prerelease; `platforms: []` means all Rex
platforms. Nonempty platform filters are currently defined only for Rex metadata.
This standalone example's `enabled: false` is illustrative, not an instruction to
replace the user's existing flags. The optional `archive_directory` places
Markdown alongside Darkness project tickets; `NOTES_DIR` is the user's existing
private notes root, not a hardcoded home. Doctor checks this raw path lexically
only, without expanding variables or checking the destination filesystem. Active
checks/export resolve `ARCANA_CHANGELOG_DIR` first, then this setting, then the
old local default only when neither is configured. Missing/invalid configured
notes roots fail rather than creating a vault or falling back. Disabled checks
do not resolve the destination. See [archive configuration and Git reading](changelog-archives.md#portable-configuration-and-git-reading)
for overrides, runtime ignores and portable reading without Arcana/refetch.

The [schema contract](../architecture/watch-configuration.md) lists exact fields,
defaults and source identity rules.

## Validate an alternate manifest

Use the existing manifest override; it replaces the entire manifest, not just the
watch section:

```bash
ARCANA_TOOLS_YAML=/absolute/path/to/tools.yaml ./scripts/arcana doctor --watch --format json
```

An explicitly configured missing/unreadable/empty path fails; this mode does not
silently validate bundled data instead.

A manifest with no `watch` section is valid and yields an empty registry. A
present section must declare integer `version: 1`, `projects`, and `relationships`;
use two empty arrays to configure nothing. Unknown fields, missing references,
duplicate IDs/origins/app-source pairs, malformed URLs, duplicate YAML keys and
unsupported versions fail explicitly. Supply one YAML document with string keys;
aliases, YAML merges, Ruby object tags and non-string key tags are not supported.

No credentials belong in this file or its URLs. Validation needs none. Passing
validation establishes metadata shape, not source availability, adoption safety,
license compatibility, a feature gap, or support for cross-machine writes.
