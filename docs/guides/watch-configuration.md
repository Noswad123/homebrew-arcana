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
replace or copy those app records. The checked-in examples already cover:

- `kitsune-herdr`: Kitsune's user-described upstream, `herdrdev/herdr`.
- `kitsune-rex`: Rex as a peer, not an ancestor.
- `djinn-opencode`: OpenCode as an upstream of the embedded UI.

All three examples retain **`enabled: false`**, even where source location is
verified. `doctor --watch` never fetches, even for enabled relationships. A separate
`check` can fetch only selected enabled sources; with these unchanged examples it
is a disabled no-op with no network or files. Activation is a future explicit
user-reviewed edit of the existing enabled flag, after reviewing the
[collection scope and limits](../architecture/project-collection.md). Source-format
qualification does not establish runtime acceptance or authorize activation.

A minimal standalone watch section looks like this (merge it with your actual
package manifest, or edit the existing entries rather than duplicating them):

```yaml
watch:
  version: 1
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
