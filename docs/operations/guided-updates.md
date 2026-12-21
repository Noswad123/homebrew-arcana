# Guided updates and recovery

## Overview

The canonical `Noswad123/arcana` manifest routes `install`, `update`, and
`self-update` through the guided updater. It inspects global Homebrew state before
any mutation, displays a plan, preserves retained kegs, and journals approved
work. Custom registries retain the legacy implementation and explicitly reject
`--repair`, `--yes`, and `--resume`; these guarantees do not extend to them.

Required platform-supported CLI formulae track pushed upstream `main` through
HEAD. Rolling HEAD can still break applications or integrations. Successful
installation is not proof of API compatibility. macOS GUI casks remain versioned
releases; automatic legacy identity repair is **formula-only**, not a GUI/cask
migration guarantee.

## Ruby runtime bootstrap

Arcana requires Ruby 3.1 or newer, not the older Ruby commonly selected by macOS's
system PATH. Invoke the shell entrypoint (`scripts/arcana` in a checkout, or the
installed `arcana` command); it probes the PATH interpreter before loading any
command module. Compatible PATH Ruby is used without invoking Homebrew, including
for offline source diagnostics and help.

If that Ruby is absent or too old, the launcher queries `brew ruby` with incidental
auto-update disabled for a compatible interpreter's absolute path. It validates
that path and executes the **fresh** interpreter from the original shell, keeping
the caller's PATH, explicit manifest, XDG locations and other environment values.
Command modules are not loaded into Homebrew's process: its Ruby globals and
filtered environment must not leak into Arcana. This fallback requires `brew` on
PATH and does not run a tap update or install/upgrade Arcana packages. Homebrew may
provision its own portable Ruby or update runtime caches. If neither runtime is
suitable, Arcana stops with a minimum-version diagnostic before loading command
modules or changing state.

Calling an older Ruby explicitly with `ruby -x scripts/arcana` bypasses shell
selection and receives that diagnostic instead; use the shell entrypoint.
Runtime selection is separate from migration approval and never authorizes repairs
or bypasses Homebrew trust checks. The [shell-launcher regressions](../../test/arcana_launcher_test.rb)
exercise the startup path, not merely Ruby's `-x` command dispatch.

## API / Interfaces

| Interface | Behavior |
| --- | --- |
| `install` | Install missing scoped packages, migrate approved stable/unlinked CLI installs to HEAD; leave linked HEAD alone. No explicit `brew update`. |
| `update` | Explicit `brew update`, re-preflight, install missing packages, migrate approved installs, refresh linked HEAD with `upgrade --fetch-HEAD`. |
| `self-update` | Scope package work to Arcana; global identity/preflight checks still apply. Verify the manager for the next invocation, without automatic re-execution. |
| `--dry-run` | Read-only inventory and plan; no package mutation, journal, lock, or Arcana state writes. It still runs Homebrew read queries. |
| `--repair --yes` | Both are required for noninteractive supported repairs. Neither alone is sufficient. |
| `--resume` | Validate and resume an unfinished journal for the same command and original scope flags. Not an override for unknown state. |
| `--include-optional`, `--no-casks` | Select package scope; preserve these flags when resuming. Linux skips casks automatically. |

When both input and output are terminals, repairs require typing exactly `yes`
to approve the full displayed plan. Ordinary plans without repairs need no such
confirmation. Changed targets, manifest, dependency metadata, or repair scope
require renewed approval. An automatic handoff's inherited `--yes` is not blanket
approval: noninteractive material changes stop for explicit `--resume` review.
This includes new identity work (tap addition/retirement or receipt reconciliation),
not only package changes. An explicit manual resume with `--repair --yes` can
approve the freshly reviewed supported plan; inherited flags cannot do so silently.

`arcana doctor` remains the existing manifest/install-state diagnostic. It is
**not** this updater's comprehensive preflight gate.

## Data Flow

1. **Read-only global preflight.** The Homebrew Ruby helper Git-inspects every
   physically installed tap checkout for dirty/staged/untracked/unmerged files,
   stashes, missing upstreams and
   local-only commits relative to upstream. Canonical and legacy Arcana origins
   must match the helper's exact allowed GitHub remotes; the legacy name accepts
   the old or renamed repository URL. Other taps still undergo cleanliness and
   upstream checks, not an Arcana origin allowlist. Virtual/API-backed core taps
   without a checkout are supported and are not Git-inspected. Local work is left
   untouched.
2. **Actual retained records, not inferred ownership.** Only real directory racks
   and version directories are treated as installed formulae. Regular Cellar
   housekeeping files such as `.keepme` and `.DS_Store` are ignored, not removed;
   symlinks and unexpected entry types still block preflight. Inventory reads all
   retained formula receipts and supported Caskroom receipt layouts, collects
   canonical/legacy ownership, and snapshots scoped formula versions, receipt
   hashes, full native prefix links, linked-keg records, `opt` targets and aliases.
   `links` covers supported roots including man pages, completions, `sbin`, libraries
   and configuration paths, not just executables; `link_state` records absences
   as well as present links. Global preflight checks operation-specific native
   cleanup directories and aliases, including prospective canonical installs
   with empty/missing racks before `Keg.optlink`, and lossless Tab serialization
   for every legacy formula receipt, not just selected packages. Sparse, expanded
   or otherwise unsupported native link layouts block before changes; do not
   attempt manual symlink fixes to bypass them. HEAD formula metadata must agree
   with filesystem state. Only digest-verified
   legacy-owned omissions from canonical formula metadata are accepted.
   Malformed/unsafe paths, foreign owners, unavailable HEAD metadata or required
   native API capabilities block the plan before mutation.
3. **Plan and approval.** Show identity work, package channels/actions, retained
   versions, original links, downtime and unchanged sources/apps. Dry run exits
   here: it does not exercise the later dependency previews or prove builds will
   succeed. After approval, acquire the private workflow lock, recheck state and
   durably save receipt preimages and operation intents before mutation.
4. **Identity first.** Add the canonical tap if absent using ordinary `brew tap`
   trust/policy checks, without bypasses. For every retained legacy formula
   receipt, require a unique exact same-name canonical formula and supported
   Homebrew `Tab` round trip. Change only `source.tap` and, when present, the
   exact legacy `source.path` to its canonical counterpart. Original bytes are
   backed up in the journal; unrelated JSON fields must remain equal. Verify
   each write and preservation of all other retained receipts. Retire the clean
   legacy tap only after no formula/cask receipts belong to it, with ordinary
   `brew untap`, never `--force`.
5. **Refresh metadata and preview dependencies.** `update`/`self-update` run
   explicit `brew update`, then repeat global preflight and changed-plan approval.
   Before builds, linked stable HEAD migrations use
   `brew deps --include-build --missing --HEAD <package>`: Homebrew's install
   dry run rejects linked stable kegs before dependency planning. Other actionable
   packages use the planned install/upgrade command with `--dry-run`.
6. **Manager first, then remaining packages.** A linked stable formula is
   unlinked, then installed with `--HEAD`, retaining old kegs. Multiple retained
   stable versions are supported when exact observed links identify the active
   one. An initially unlinked installation gets an approved HEAD install; the
   updater never chooses an arbitrary retained stable keg to activate. Verify
   zero-exit command evidence, linked HEAD, `opt`, and original receipt hashes
   after each build. Stop at the first failure; do not continue with independent
   tools. Ordinary canonical cask installs/upgrades use constrained receipt
   transitions: verify approved recipe/version, canonical owner/source path and
   receipt preimages. Only the authorized installed version's receipts may be
   replaced on upgrade; unrelated older histories remain retained. This is not
   legacy cask identity mutation, nor a claim that all cask receipts are immutable.
7. **Verified manager handoff.** For `update`/`install`, a changed manager bundle
   is verified under `<brew-prefix>/opt/arcana`, including entrypoint, manifest
   and packaged modules. The updater executes that stable `opt` entrypoint with
   the same command, `--resume`, scope and approval flags. Journal provenance,
   hashes and postimages are validated again by installed code. The handoff binds
   remaining identity work and trusted tap state as well as package/dependency
   metadata; new retirement/reconciliation work requires renewed approval.
   Remaining work is re-evaluated. Standalone `self-update` never automatically
   re-executes; use the refreshed manager on the next invocation.

Homebrew calls disable incidental auto-update, install cleanup, installed-dependent
checks and analytics in their scoped environment. Explicit metadata updates,
dependency installation and builds are not transactional. Prefix commands may be
unavailable during stable migration; retained `opt` targets do not guarantee
uninterrupted availability.

Native Homebrew mutation commands inherit terminal/stdin/stdout/stderr for normal
trust prompts and live progress; run Arcana in the foreground when using a
controlling terminal. Approval flags do not bypass Homebrew trust policy. Read
queries and the private Ruby helper use bounded pipes instead.

## Edge Cases

### Prefix trust and native layout support

The helper requires a user-owned Homebrew prefix and process membership in its
trusted group. User-owned group-writable directories (for example mode `0775`)
are accepted only with that trusted prefix group; world-writable paths are refused,
and receipt files may not be group-writable. This is a **trusted group co-owner
model**, not hardening against hostile multiuser/group co-owners. These Homebrew
directory rules do not relax the separate private journal requirements below.

### Durable journal and interrupted work

The journal is
`${XDG_STATE_HOME:-$HOME/.local/state}/arcana/update/<prefix-hash>/active.json`,
where `<prefix-hash>` is the first 24 hex characters of SHA-256 of the resolved
Homebrew prefix. Its private directory/lock and owner-only files are validated;
unsafe ownership, permissions, symlinks, oversized files or invalid schema stop
the workflow. Writes are atomic and fsynced. `last.json` records completion;
small journals and receipt backups are intentionally retained as recovery evidence.
Do not delete or edit them to force a retry.

Resume validates command, prefix, original optional/cask flags, completed steps,
receipt hashes, manifest/scope changes and any manager-handoff provenance. An
interrupted step continues only with its exact recorded preimage or recognized,
verified postcondition—not guesses about what probably ran. Package operations
persist stage `command_succeeded` and `command_status: 0` immediately **after**
the native command exits zero, before postflight verification. A linked HEAD
alone is not completion proof: Homebrew may link before finishing. A new HEAD
observed at interrupted `install_intent` without durable success evidence is
compensated when verifiable or refused, never reported as success.

Resume can verify a recorded successful command without replaying it. A retry
with no partial build/state change is supported when the exact recorded state,
metadata and remaining plan checks pass, including fresh approval where required.
Interrupted `brew update`, stable/cask commands without success evidence and an
unchanged HEAD refresh without success evidence cannot be blindly replayed.
After a manager handoff, use the verified installed entrypoint reported by the
error, not the checkout; unset `ARCANA_TOOLS_YAML`
and `ARCANA_UPDATE_HANDOFF_TOKEN` for explicit manual resume as instructed.

For a failed HEAD build, verified compensating recovery uses native Homebrew
`Keg` APIs to restore the exact original full prefix-link/linked/opt/alias state,
including recorded absences, only when receipts, current state and link ownership
permit it. Multiple retained
stable kegs are not a reason to guess a rollback target. Foreign links, unexpected
kegs or unsupported alias layouts stop recovery with evidence. There is **no
public `--rollback` CLI** and no suite-wide transactional rollback.

A linked stable keg with an already-retained HEAD keg is blocked rather than
automatically selecting or replaying it; inspect the intended keg with a maintainer.
An unknown partial HEAD keg may remain after original stable links are restored.
It is retained, not deleted, automatically activated or automatically retried.
Resume can stop even after successful compensation because a retained HEAD lacks
successful-build proof. Preserve the journal and observed keg/link state for
maintainer review; do not follow the generic resume suggestion as a promise of
automatic recovery.

### Unsupported legacy casks and local work

Any discovered legacy cask receipt blocks global preflight **before changes**, even
with `--no-casks` or `self-update`. Automated `Cask::Tab` mutation is explicitly
unsupported. Seek maintained, version-supported Homebrew migration or a separately
reviewed manual procedure with receipt/link evidence and backups. This guide
provides no force command, receipt-edit recipe or uninstall/reinstall workaround.
See the conditional redirect route in [tap rename](tap-rename.md).

Dirty installed taps, stashes and local commits are preserved blockers. Resolve
their disposition separately with their owner; no reset, stash-drop, cleanup or
manual merge is part of this workflow. A development clone's state is separate
from Homebrew's installed tap and does not make that installed tap safe.

Source selections are inspected read-only when possible; dev selections produce
an informational warning and remain dev. Updates do not write notes, source
configuration or dispatchers, rebuild dev payloads, switch sources, or restart
applications. Optional `arcana source use brew coven mw` is a **separate,
explicitly consented** source-selection operation, not a recovery step.

## Example usage

From a complete reviewed checkout with the canonical manifest (and no unintended
`ARCANA_TOOLS_YAML` override):

```sh
scripts/arcana update --dry-run
# Mutating: execute only after approving the plan/deployment scope.
scripts/arcana update
# Noninteractive supported repairs, only after reviewing that full plan:
scripts/arcana update --repair --yes
# Resume the same command; repeat original scope flags, if any:
scripts/arcana update --resume
scripts/arcana update --resume --no-casks --include-optional --repair --yes
```

The last two lines are alternatives, not successive steps. For an installed
guided manager use `arcana` instead; after handoff follow the exact installed
`opt` entrypoint and flags reported by the updater. Resume is valid only for an
unfinished workflow and can refuse uncertain state.

### Deployment gate

An older installed Arcana cannot acquire these guards from checkout edits alone.
Publish and review the coordinated manifest, HEAD formulae, entrypoint and modules;
`Formula/arcana.rb` packages both new updater files. A complete reviewed checkout
can bootstrap the manager with `scripts/arcana self-update --dry-run`, then, only
under **explicitly approved execution**, `scripts/arcana self-update`. This still
has global identity effects and may require repair approval; it is not merely a
manager-file copy. Accept the installed bundle and manifest before broader work.
Do not bootstrap through an old manager's destructive legacy refresh path.

### Validation and deployment boundary

Isolated fake-Homebrew validation covers workflow/adapter behavior and CLI
dispatch; backend fixtures exercise native Ruby processes and PTY prompt/progress
handling. Read-only real Homebrew inventory checks provide separate compatibility
evidence, not mutation acceptance. Neither establishes a completed live migration.
Destructive/native Homebrew compatibility and macOS cask behavior remain release
gates requiring separately approved execution and review on supported targets.
Documentation edits do not deploy the manager or authorize that execution.

## Related files

- [CLI dispatch and options](../../scripts/arcana).
- [Workflow, approval, journal and handoff](../../scripts/arcana-update.rb).
- [Homebrew-private inventory, Tab and Keg adapter](../../scripts/arcana-brew-helper.rb).
- [Manifest](../../tools.yaml) and [manager packaging](../../Formula/arcana.rb).
- [Workflow tests](../../test/arcana_update_test.rb) and
  [adapter tests](../../test/arcana_brew_helper_test.rb).
- [CLI dispatch tests](../../test/arcana_update_cli_test.rb) and
  [native-process/PTY backend tests](../../test/arcana_update_backend_test.rb).
- [Tap rename and redirect prerequisites](tap-rename.md) and
  [source-selection contract](../../README.md#select-dev-or-homebrew-executables).
