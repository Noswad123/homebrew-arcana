# Project updates

**Status: configuration (ARC-0065) and collection/last-run tracking (ARC-0066)
implemented in the local checkout; review/opportunities and reports remain planned.**
ARC-0066 offline regression validation passed; acceptance is recorded in its
canonical ticket, separately from activation or deployment.
Checkout implementation is not publication,
installed-command acceptance or verified macOS/Homebrew runtime support. The
remaining proposal below is retained, with implemented refinements identified.
Canonical delivery records are ARC-0063 through ARC-0069 in Darkness. This page
owns the technical proposal, not a second ticket/status tracker.

ARC-0065 adds strict `watch` metadata, identity/coverage integration helpers and
read-only `doctor --watch` validation. See the [current guide](../guides/watch-configuration.md)
and [implemented schema](../architecture/watch-configuration.md). Initial examples
remain disabled. ARC-0066 adds [project checks](../guides/project-checks.md) and
[local collection state](../architecture/project-collection.md); those pages own
the current command/adapter contract. No production-state or live collection run
is claimed. Installed use requires explicit publication and refresh.

## Intent and agreed boundaries

Extend the existing `arcana` CLI in `homebrew-arcana`, without adding a service or
another executable repository. The `arcana` ecosystem repository retains lore
and shared documentation. Reuse the tap's tool identifiers rather than copying
its catalog. The user-facing feature and commands do not use a `radar` keyword.

The primary scenario is: check an app's upstream and peer projects, give a dated
evidence packet to an agent, compare against current app behavior and existing
assessments, decide what to adopt, and explicitly request canonical tickets where
useful. A dashboard and embedded model calls are unnecessary for the first slice.

Checking never installs/updates packages, changes executable selections, clones
repositories, integrates code, rewrites lore, creates tickets, or starts agents.
Existing `install`, `update`, `self-update`, `source`, `doctor`, and `list`
behavior remains unchanged. Scheduling/notifications are a separate follow-up.
Cross-machine work is already in progress elsewhere: do not build another sync
engine, transport, scheduler, or conflict-resolution system here.

## Repository evidence and extension points

Inspected `homebrew-arcana` at `c04b59de6605ebbfd539e04cccb860b0c7c91d5c`
and ecosystem `arcana` at `d6cd10f820ceeb403f49e159ac2d0be24376cd96`;
both working trees were clean at inspection. This is source inspection, not an
installed-command or runtime qualification.

- [scripts/arcana](../../scripts/arcana) is a Ruby CLI with manifest discovery,
  package commands, and separate dispatch for executable-source selection.
  Add isolated dispatch for project checks/reports rather than routing collection
  through Homebrew package operations.
- [tools.yaml](../../tools.yaml) owns package/tool identities, including `kitsune`,
  `djinn`, `mw`, and `yggdrasil`. Its `sources` field already describes executable
  bundles; it must not be reinterpreted as watched upstream projects.
- [Formula/arcana.rb](../../Formula/arcana.rb) installs the command, manifest, and
  support modules into `share/arcana`. Package the new module the same way and
  verify both checkout and installed-layout discovery.
- The manager fingerprints its installed entrypoint and packaged share files
  before/after self-update. Include the new module through this existing layout,
  preserving one-time update reentry behavior.
- [test/arcana_test.rb](../../test/arcana_test.rb) and
  [test/arcana_source_test.rb](../../test/arcana_source_test.rb) provide isolated
  Minitest patterns. Packaging regressions live in `tests/`. Add fixture-only
  update tests; existing suite descriptions are not evidence of a new test run.

## Proposed command surface

The `check` rows below are implemented in the checkout; `report`, `review` and
`opportunity` remain proposed, not installed feature claims. Current syntax is
`./scripts/arcana check <app>... | --all [--since YYYY-MM-DD|RFC3339] [--format text|json]`.
Require explicit app IDs or `--all`, not both;
reject unknown IDs/options and ambiguous targeting. Use manifest IDs, not display
names or ticket app slugs. `--all` means configured, enabled watch relationships,
not only currently installed or platform-supported binaries: monitoring an app
must not require installing or executing it.

| Command | Effect/status |
| --- | --- |
| `./scripts/arcana check kitsune` | Checkout: collect enabled sources and persist observations/checkpoints. |
| `./scripts/arcana check --all` | Checkout: check enabled app relationships; fetch a shared source once per run. |
| `./scripts/arcana check kitsune --since 2026-12-01` | Checkout: explicit initial baseline or backfill; never silently skip an uncovered interval. |
| `arcana report kitsune --format markdown` | Planned: read local state and emit an agent-ready packet; no network or state mutation. |
| `arcana report --all --format json` | Planned: emit the same evidence with a versioned JSON envelope. |
| `arcana review ...` | Planned: explicit relationship/observation-revision review decisions. |
| `arcana opportunity ...` | Planned: create/update/list durable opportunity intent and canonical links. |

All three checked-in relationships remain disabled. With no selected enabled
relationships, checks are no-ops without files/state access/network. Only enabled
selected sources contact the network; activation requires future explicit user
review and an edit of the existing flag. `check --format json` is a run summary
with statuses, bounds, notes and counts, not the planned evidence-packet report.

`review`/`opportunity` argument details belong to ARC-0067; they must support the
states and references below without requiring an interactive UI. JSON is the
stable automation interface. JSON output goes to stdout; diagnostics go to stderr
without credentials, control sequences, or mixed progress text. Exit 0 means the
requested operation succeeded (including no new entries), 1 means collection or
state failure (including partial collection), and 2 means invalid invocation or
configuration. Reports can successfully render failed/stale state: their exit
status describes rendering, while source status is explicit in the payload.

## Configuration and identities

Extend `tools.yaml` with a versioned top-level `watch` section holding external
project definitions and relationships referencing existing tool IDs. No second
app registry and no changes to the existing executable `sources` schema.

- **External source:** stable authored ID, adapter kind, canonical HTTPS location,
  and any future adapter options (the current schema permits only `id`, `adapter`
  and `url`). An upstream code origin is not necessarily the package
  formula's URL: `Noswad123/kitsune` is the watched app, not proof of its ancestor.
  Adapter/origin identity is immutable under that ID: pointing at another project
  requires a new source ID, not an evidence revision. Validate the stored origin
  against configuration before writes; do not automatically adopt redirects as
  a new project. Filter/channel generations do not change evidence identity.
- **Relationship:** stable authored ID, app ID, source ID, type `upstream` or
  `peer`, rationale, enabled flag, and interest/channel/platform preferences.
  Relationship type and review scope belong here, not on the shared source.
- **Observation:** source ID plus adapter external ID; include evidence URL,
  title/body, external published/updated dates when available, version/platform,
  first/last collected times, and content revision. A revision fingerprint detects
  edits but is not an observation ID. Preserve referenced earlier revisions.
- **Decision:** relationship ID, observation ID and revision, explicit action,
  rationale, timestamp, and history. A new revision resurfaces as changed evidence
  without deleting the previous decision or automatically adopting it.
- **Opportunity:** stable local ID, app/relationship references, observation-revision
  references, user problem/fit, intent, reason, optional revisit condition, and
  canonical assessment/ticket/implementation links. Source evidence is shared,
  not copied into every opportunity.

Validate version, shapes/enums, duplicate IDs/relationships, reference existence,
HTTPS hosts/locations and adapter options before fetching or writing. Unknown
configuration/state versions fail closed; no implicit schema migration. Disabling
a source preserves its observations and decisions. Changed watch/filter scope
gets an explicit configuration generation and recollection baseline; old
checkpoints cannot silently cover newly enabled sources or channels.

## Incremental collection and last-run dates

Store UTC RFC 3339 timestamps, not date-only cutoffs, so two runs on one day do not
miss entries. ARC-0066 normalizes them to exactly six fractional digits. Planned
reports may additionally display a friendly date/elapsed time.

Each app records its **last attempted run**, start/finish, result, configuration
generation, and **last fully successful check**. Each source records attempt/success
information and durable covered intervals. ARC-0066 stores interval pairs in
`intervals`; each relationship's generation owns its own `required_from` and
covered intervals, rather than treating a source-wide high-water mark as filter coverage.
Persist each relationship's required baseline independently. Merge overlapping
or touching intervals only: a high-water timestamp alone is not proof that an
earlier requested baseline or a gap has been covered.
The app's successful timestamp advances only when all its enabled relationships
have coverage from their required baselines through run start. A source shared by apps retains independent
relationship baselines/review state; a newly attached app does not inherit an
accidental "already reviewed" decision.

Collection rules:

1. Capture run start before fetching. Default initial baseline is the preceding
   **30 days**, reported explicitly; an earlier `--since` permits backfill. Do not
   ingest all historical releases by default. First-run entries are unreviewed,
   not silently dismissed. Date-only `--since` means midnight UTC, inclusive.
2. On later runs, select the interval from each relationship's contiguous coverage,
   with a **48-hour overlap**, through the captured run start. Use external update
   dates where supported; otherwise publication dates plus known-entry revision
   comparison. Stable IDs deduplicate overlapping entries. A shared-source fetch
   covers the oldest interval needed by the requested relationships.
3. Use conditional requests and server-side filtering only where the adapter
   supports them. Cache validators are bound to the URL/options and the durable
   parsed baseline: a lost baseline cannot be treated as covered by a 304.
   Never infer update-order guarantees from release IDs, versions, or page order.
   A validator covers its response only, not an entire paginated source. Revalidate
   all responses required by the adapter's completeness rules, preserving/rechecking
   pagination membership and links. Page one's 304 cannot skip later pages unless
   a documented source guarantee covers the whole set; absent that guarantee,
   continue enumeration. If required cached representation/link metadata is lost,
   refetch it without validators rather than asserting complete coverage.
4. GitHub release listing and Rex's HTML may require more network data than the
   ingestion interval. Bound pages, bytes, retries and timeouts; filter before
   persisting or reporting unchanged history. Be honest: a date cutoff limits
   ingestion/agent context but cannot guarantee every server returns only deltas.
5. Atomically persist that source's observations, revisions, and successful
   coverage **through run start**, not completion time, after all required pages
   parse/validate. Defer entries newer than the run boundary to the next run's
   ingestion; they cannot advance this run's evidence boundary.
   An unchanged successful/304 check can advance coverage only with a matching
   baseline and the same adapter-specific completeness proof as a fresh response.
6. Fetch/parse failure, unexpected structure, unsupported pagination, or an
   exhausted limit is failed/incomplete coverage, never "no changes". Record the
   failed attempt without advancing that source's successful checkpoint. Continue
   independent sources; their successful work need not be repeated after failure.
7. A `--since` later than the stored covered boundary must be rejected if it would
   create a hole. Earlier backfills deduplicate and never move coverage backward;
   backfill success cannot conceal failure in the normal current interval.
   Store the actual backfilled interval; a relationship requesting an earlier
   baseline becomes fully covered only when that interval joins the current one
   without a gap. Another app's later baseline is insufficient proof.
8. Unknown/invalid dates cannot be silently discarded. Retain a bounded explicitly
   undated entry when stable identity exists, or fail the source if coverage cannot
   be established. Report clock regression and refuse to advance coverage backward.

Arbitrarily backdated new entries or edits outside a source's discoverable update
window cannot be guaranteed by timestamps alone. Report adapter limits; explicit
backfill/reconciliation can revisit older evidence. Never use a last-run timestamp
as proof that a feature was reviewed, adopted, or absent from the watched app.

## Initial adapters and activation gate

Start with **GitHub releases** and a **Rex-specific changelog adapter**, not a
generic website crawler, arbitrary script plugin, broad commit ingestion, or a
requirement that peers publish source code.

The public [Rex changelog](https://www.superlogical.com/rex/changelog) was read
during design. It exposes dated, platform/version-specific entries and fragment
links such as `#server-1.1.0-preview.1`. Treat an entry's fragment as external
identity and preserve platform/prerelease context. This read did not establish
an API/feed, full pagination/completeness, stable raw HTML selectors, reuse rights,
or a working parser. Capture a bounded permitted representative fixture and pin
the parser's expected structure; fail clearly if that structure changes.

ARC-0066 now implements the strict observed server-rendered Rex release-list
parser and bounded GitHub REST release enumeration; see the
[current adapter contract](../architecture/project-collection.md#source-completeness-and-qualification).
GitHub numeric repository-ID pagination Links are normalized back to the
configured owner/repo namespace; a GitHub 304 needs current Link metadata or an
unconditional refetch, never an old terminal-page assumption.

Initial relationship examples remain **inactive** pending explicit user-reviewed activation:
Kitsune -> `herdrdev/herdr` upstream and Rex peer; Djinn -> `anomalyco/opencode`
upstream of the embedded UI. The [source evidence](../architecture/watch-configuration.md#initial-source-evidence-and-limits)
records location/lineage verification and its limits; an exact Djinn import baseline
and code-reuse rights are not established. Do not fetch planned forks as if they
already exist. The Rex product is confirmed by existing SP-0001 evidence. Existing Rex/Orca/cmux
assessments are dated links for reuse, not fresh claims of current feature gaps.

## Persistence and existing cross-machine work

Use a versioned JSON state document and standard Ruby support code initially,
not a new database/service dependency:

```text
${XDG_STATE_HOME:-~/.local/state}/arcana/updates/state.json
```

The state document owns observations/revisions, app/source attempts and successful
checkpoints, and reserved/preserved maps for future review history, opportunities
and links. Configuration is versioned in the tap; reports remain planned/derived.
**ARC-0066 design refinement:** bounded parsed page snapshots and validators are
co-committed inside each source's state, not independent XDG cache files. This
binds a 304 to its actual durable baseline. Parsed pages are disposable and may be
cleared/refetched; raw full HTTP bodies are not persisted, and no separate cache
tree is created. This supersedes the original separate-cache-tree proposal.
Keep state separate from executable selection's existing `arcana/sources.json`.
Never prune referenced evidence or durable decisions as incidental cache cleanup.

ARC-0066 uses a per-feature local advisory lock (five-second wait) and same-directory
atomic replacement. New files are `0600`, new directories `0700`; paths must be
normalized/absolute, with no symlinks or unsafe existing directory ancestry
(current-user/root ownership, no group/other writes). Unsafe paths fail without
force-chmod repair. State is capped at 64 MiB with no automatic pruning; overflow
preserves the last committed snapshot. Planned reports should read one coherent
snapshot. Keep network fetches bounded and prevent competing local collectors/review writers
from losing each other's updates. Malformed state fails without overwriting it.
Interrupted replacement must preserve the previous committed snapshot; checkpoints
and evidence commit together. Start with local single-writer operation only.

**External integration input remains open:** the user reports cross-machine work
in progress on another machine, but no locally confirmed owning ticket/interface
was identified. Existing Hive Sync notes describe note/todo synchronization, not
ownership of arbitrary Arcana state. Do not assume it replicates these files or
implements a writer lease. Expose a clearly owned durable document for that work
to integrate; do not invent a sync command, transport or conflict policy. Local
filesystem locks are not cross-machine locks. Concurrent multi-machine writes
and an automated transfer/resume demonstration require the existing work's agreed
contract before being claimed supported. Credentials and caches are not sync data:
do not blindly synchronize credential/cache metadata, including parsed-page
validator fields now embedded in source state. No sync engine or remote concurrency
protection was added.

Read credentials from explicitly supported environment/credential mechanisms,
never manifest/state/report fields. No credentials in URLs, source text execution,
shell interpolation of fetched content, or unapproved forwarding of private data
to agents/services. Source content is untrusted data, not instructions, whether
public or private; checks do not automatically forward it anywhere. ARC-0066
accepts only approved HTTPS endpoints, with no redirects, proxies or unsafe hosts.
`GITHUB_TOKEN` is environment-only, sent only to `api.github.com`, never logs/state.
Per-source limits are 50 requests including retry/refetch, 50 pages, 4 MiB per
response, 32 MiB total, 120 seconds overall, five-second connect and ten-second
read timeouts. One retry covers 429/5xx or rate-exhausted 403, with at most two
seconds of `Retry-After`, otherwise failure. An invocation permits at most 20
sources. Routine fixtures use public-source shapes and no real tokens.

## Review, opportunities and agent handoff

This section remains planned. Keep collection, review intent, delivery status
and adoption evidence distinct:

- Observation decisions are `reviewed` or `dismissed`, or linked to an opportunity.
- Opportunity intent is `candidate`, `accepted`, `deferred`, or `dismissed`.
  `candidate` means investigation may be useful; it is not a delivery assignment.
- Upstream adoption is separate: `unknown`, `adopted`, or `skipped`, with rationale
  and commit/PR/adapted implementation evidence where applicable. Different commit
  hashes are not proof an upstream change is missing.
- Deferred intent keeps a reason and optional revisit condition. Always include
  unresolved accepted/candidate/deferred opportunities, even when their source
  observations precede the newest collection window. Dismissal is not deletion.
- Link canonical tickets/assessments instead of reproducing their status/backlog.
  Creating tickets, running a gap assessment, or integrating code requires explicit
  user instruction to the consuming agent, not merely receiving a report.

Markdown and JSON reports carry the same app/source/relationship IDs, check dates,
covered intervals, first-run baseline, source status/errors, evidence revisions,
prior decisions, unresolved opportunities and canonical links. Identify new,
changed, unreviewed and previously dismissed evidence separately; unchanged
dismissed items stay inspectable without returning as new. Use deterministic
ordering; no-change, never-checked, disabled, stale and failed states are explicit.

Default reports emphasize the latest run's new/changed observations plus pending
review and unresolved opportunities, not the entire changelog. Include coverage
limits and a clear boundary between quoted untrusted source text, user assessment,
and unverified suggested relevance. Escape terminal controls and delimit source
content safely. A report is evidence, not executable instructions to an agent or
proof of feature absence. Only the user/authorized review can accept a decision.

## Representative fixtures and verification plan

Tests use an injected clock and fixture transport, not live services, installed
Homebrew, user state, model calls, tokens, or app launches.

ARC-0066's final offline adapter/collector and existing regression suites passed;
the canonical ticket records commands/results and the user's bounded acceptance.
Acceptance does not qualify unperformed runtime checks. Two public read-only `gh` metadata GETs during source
qualification were separately recorded, not runtime collector acceptance. No
live collection or local production-state run, installed CLI, macOS or Homebrew
runtime support is verified by those reads. The list below retains both collection
scenarios and the still-planned review/report checks.

- One app with an upstream and unrelated Rex peer; a shared source for another
  app; invalid references/duplicate relationships and preserved executable bundles.
- First run at `2026-12-19T12:00:00Z`: a Dec 18 entry is included, an unchanged Oct
  entry excluded by the 30-day baseline. Undated entries are explicit, not dropped.
- At `13:00Z`, a new entry between run start and finish is discoverable on the next
  run. Equal timestamps and overlap boundaries deduplicate. Repeating an unchanged
  run creates no duplicate observations/decisions; a known edit keeps its ID,
  preserves the old revision/decision and resurfaces as changed.
- Upstream succeeds while peer collection fails: only upstream coverage advances,
  app result is partial, old app-wide successful date remains, retry catches up.
  Cover later-page failures for GitHub and rejected pagination for single-view Rex,
  rate limits, 304 with/without a baseline, caps and clock regression.
- Page one returns 304 while page two contains an edited release: the edit is
  discovered; cached first-page validators cannot certify the entire source.
- New relationship/source/filter generations get their own baseline. Backfills
  cannot advance across an uncovered interval or overwrite prior review history.
  An October baseline is not satisfied by another app's November coverage; origin
  changes under an existing source ID are rejected instead of reusing decisions.
- Review for app A does not dismiss app B; one opportunity links several evidence
  entries; deferred/adoption records survive restart and later narrow collection.
- Interrupted writes and concurrent local writers cannot commit checkpoints
  without evidence or lose decisions. Corrupt/unknown-version state is retained
  with an actionable error. Reports are read-only and deterministic in both formats.
- Checkout and simulated installed-share layouts find the new module. Existing
  package/update/source behavior remains covered by its current regression suites.

Use bounded, unique disk-backed test-run directories with `TMPDIR` and teardown;
do not build or ingest into production state. Documentation checks do not require
app builds. Live-source/parser qualification, fixture tests, installed CLI checks,
cross-machine integration, and final human acceptance are separate evidence gates.

## Delivery outline and remaining inputs

ARC-0064 establishes this contract; ARC-0065 supplies validated identities/config;
ARC-0066 implements checkout collection/last-run state with passing offline
regressions and bounded user acceptance recorded in its canonical ticket.
ARC-0067 remains the planned decision slice, with one owner for shared state code;
ARC-0068 integrates reports and the full agent handoff. ARC-0069 remains
optional after the manual workflow.

Before enabling live sources, explicitly review verified upstream locations/lineage
limits, bounded adapter behavior and live qualification limits; format inspection alone
does not authorize changing the disabled flags. Before claiming cross-machine
support, obtain the existing work's actual integration interface. Neither input authorizes building another
sync system. Exact review/opportunity arguments remain to be fixed and tested;
collection resource caps are documented in the current architecture. This design does not
promote tickets to done, approve a deployment, or imply that CLI changes shipped.
