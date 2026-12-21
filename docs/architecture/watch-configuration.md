# Watch configuration contract

Implemented by [arcana-watch.rb](../../scripts/arcana-watch.rb) for ARC-0065.
This module is a configuration contract, **not a collector or persistent decision store**.
ARC-0066's separate [collection implementation](project-collection.md) consumes it.
See the [guide](../guides/watch-configuration.md) for validation commands and the
[project-updates plan](../plans/project-updates.md) for scope and unresolved boundaries.

## Ownership and loading

`tools.yaml` remains the app/package registry. A separate top-level `watch` field
describes external projects and app relationships. Existing executable `sources`
bundles are unchanged; no lore or watched-app files are modified.

`ArcanaWatch.load(path)` strictly parses one YAML document with string mapping
keys, rejects duplicate interpreted keys, aliases, YAML merges and object tags, and returns a
validated `ArcanaWatch::Registry`. `ArcanaWatch.registry(hash)` validates an
already loaded manifest. The latter cannot detect duplicate keys already discarded
by another YAML parser; collection uses the strict loader for files.
Schema/URL errors identify the field without echoing its potentially sensitive
value. No network, subprocesses, credential lookup or state access is required.

`doctor --watch` dispatches before package commands, loads the support module from
the checkout or installed `share/arcana`, and emits text or normalized JSON.
`Formula/arcana.rb` packages the module; the existing update fingerprint covers
packaged share files. Module and manifest discovery also handle a directly
symlinked public entrypoint without invoking Homebrew to resolve its prefix.

## Version 1 schema

No `watch` field means an empty version-1 registry. A present section permits only
`version`, `projects`, and `relationships`, all required, plus optional
`archive_directory`. `version` must be integer
1; both collections must be arrays. There is no implicit upgrade/coercion.

`archive_directory`, when present, is a nonblank valid UTF-8 (or ASCII) string of
at most 4096 characters without control/format characters. It must be a normalized
absolute path, `~/...` (also bare `~`), or literal `${NOTES_DIR}/...`. Empty,
relative, repeated/trailing slash, `.`/`..`, other variable and backtick spellings
are rejected. The validator uses synthetic portable roots: no environment lookup
or destination filesystem access. `Registry#archive_directory` and `to_h` retain
the frozen raw value, not an expanded path; absent settings remain absent in JSON.
Doctor therefore does not establish effective destination readiness. The
[destination resolver](changelog-archives.md#api--interfaces) handles precedence,
supported expansion and existing-notes-root validation for active writes.

Project entries contain exactly:

| Field | Contract |
| --- | --- |
| `id` | Unique stable lowercase alphanumeric/hyphen slug, 1–64 characters, alphanumeric ends. |
| `adapter` | `github-releases` or `rex-changelog`; selects the separate bounded collection adapter. |
| `url` | Canonicalizable approved HTTPS repository/changelog location. |

GitHub permits `https://github.com/OWNER/REPO`, optional trailing slash/default
443 port, normalized to lowercase owner/repository/host. Clone `.git` URLs,
encoded paths, extra path components, credentials, queries/fragments, nondefault
ports and other hosts are rejected. Rex permits only
`https://www.superlogical.com/rex/changelog` with optional trailing slash/default
port. Duplicate normalized origins must reuse the existing source ID, not add a
second project. Every project must be referenced, even by a disabled relationship.

Relationship entries contain:

| Field | Required/default | Contract |
| --- | --- | --- |
| `id` | Required | Unique stable slug, same syntax as source IDs. |
| `app` | Required | Exact existing required/optional formula/cask `name`; no command aliases or platform/install filtering. |
| `source` | Required | Existing project ID. |
| `type` | Required | `upstream` or `peer`, local to this relationship. |
| `rationale` | Required | Nonblank string, maximum 4096 characters, no control/format characters. |
| `enabled` | Required | Strict boolean, not a string/number. |
| `interests` | `[]` | Unique nonblank review-context strings, not fetch filters. |
| `channels` | `[prerelease, stable]` | Unique nonempty subset of `stable`, `prerelease`. |
| `platforms` | `[]` (all) | Unique subset of Rex `ios`, `mac`, `server`, `windows`; nonempty filters rejected for GitHub metadata. |

Preference arrays contain at most 64 strings, each at most 200 characters and
without control/format characters. Unknown fields, unsupported values, duplicate
`[app, source]` pairs (even with different IDs/types), ambiguous duplicate registry
names and missing references are rejected. A shared source can have many distinct
app relationships; the source itself is not globally upstream or peer.

The registry owns a detached, deeply frozen snapshot. `projects`/`relationships`
are ID-keyed maps; `to_h` is a versioned document with arrays sorted by ID and
preference lists sorted deterministically. It does not rewrite the user's YAML,
freeze input objects or alter package/executable metadata. The JSON is normalized
configuration, not observations, source health or collection results.

## Identity and coverage integration hooks

`Registry#source_origins` produces source-ID -> `{adapter, url}` snapshots.
`assert_compatible_origins!(previous_origins)` validates prior origin metadata,
rejects a changed adapter/location under an existing source ID, and permits
additional or retired IDs without mutating input. Locations use the same
normalization as current configuration. It does not persist or retrieve history.

**Implemented collector obligation:** active ARC-0066 checks retain the original
identity of retired IDs and call this helper against durable history before
collection writes. Changed relationship app/source identity also requires a new
relationship ID. Disabled no-ops do not inspect history. Stateless
`doctor --watch` cannot know whether yesterday's file used a different location;
passing it alone is not proof of historical identity compatibility. Different
origins require new IDs, while ordinary filter changes keep evidence identity.

`coverage_generation(relationship_id)` is a deterministic SHA-256 fingerprint of
version, relationship/app/source identity, canonical source adapter/location,
channels and platforms. It changes when those coverage inputs change, but not
when YAML/preference order, enabled state, rationale, interests or relationship
type or archive destination change: those do not change which source records an adapter must retrieve.
Changing a role does not imply adopting evidence. Unknown relationship IDs fail.

The fingerprint is not a timestamp, observation ID, review/adoption marker or
cross-machine locking protocol. The separate collector stores successful interval
bounds and per-app/source attempts in [local state](project-collection.md#persistence-and-cache-refinement).
This configuration module itself introduces no runtime state or synchronization.

## Initial source evidence and limits

The user enabled all verified collectable relationships in the
[source coverage map](../guides/watch-configuration.md#edit-the-existing-manifest).
Inspect `doctor --watch`; destination changes preserve these flags.
Verified source locations and historical provenance are:

- **Herdr:** `https://github.com/herdrdev/herdr`. Kitsune's README identifies the
  fork; its historical README at `e8174caeb7dd2fc68898644d7cb996c7140f428c`
  identifies `ogulcancelik/herdr`, which public GitHub metadata resolves to the
  current location. That commit is an ancestor of the inspected local Kitsune
  checkout and exists publicly in Herdr. GitHub fork-network metadata is not the
  basis for this lineage claim.
- **OpenCode:** `https://github.com/anomalyco/opencode`. Djinn's embedded UI README
  links this project's releases/build workflow and its license credits OpenCode.
  This establishes location/provenance context, not an exact imported revision or
  whole-repository GitHub fork relationship. The local Djinn history is shallow.
- **Rex:** `https://www.superlogical.com/rex/changelog`, the public product changelog
  already identified by canonical SP-0001. It is a peer source without a required
  public Git repository. This location evidence alone does not qualify parsing;
  the separate [adapter contract](project-collection.md#source-completeness-and-qualification)
  describes the implemented single-view parser and its limits.
- **Lazygit:** `https://github.com/jesseduffield/lazygit`, verified through public
  repository metadata. Yggdrasil's relationship is peer/inspiration with planned
  incorporation, not an existing fork/import claim. Collection is enabled; this
  metadata change did not fetch releases or begin integration work.
- **Superfile:** `https://github.com/yorukot/superfile`, verified public repository;
  Wyrm's README explicitly declares a Superfile fork. This is documented lineage,
  not an independently inspected shared Git commit or code-reuse license audit.
- **Orca:** `https://github.com/stablyai/orca`, and **cmux:**
  `https://github.com/manaflow-ai/cmux`, verified public repositories. Existing
  Arcana evaluations dated 2026-11-24, with 2026-12-06 routing updates, explicitly
  compare them with Kitsune/Coven/Djinn. Orca's setup/worktree research also routes
  to Yggdrasil. These are peer/context mappings, not current feature-absence evidence.
- **Rex fan-out:** existing SP-0001 explicitly compares Rex against
  Kitsune/Coven/Djinn boundaries, so the single Rex source informs all three.
  Comparison interests do not automatically filter facts or authorize implementation.

Source identity checks are not release/channel availability tests, an app-gap
assessment or a license audit. Historical Herdr README licensing and current
Kitsune licensing text differ; this slice neither resolves that discrepancy nor
authorizes code reuse. Do not infer reuse permission from a package formula.
