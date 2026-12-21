# Rename the Arcana tap

## Scope and deployment gate

This is the prepared procedure, **not a record of a completed migration**.
Source changes alone do not rename GitHub, move an installed tap, reconcile
receipts, or replace installed Arcana. Publication, repository rename, and each
machine's cutover require separate execution and verification.

For the canonical manifest, [guided updates and recovery](guided-updates.md) is
the current implementation-backed path for supported **formula** identity repair
and stable/unlinked-to-HEAD migration. It replaces generic manual recovery steps
for those supported states, including an already-present destination tap. The
original Homebrew redirect procedure below remains a conditional alternative,
not a prerequisite for the guided route. Do not combine the routes blindly.
Neither route is live deployment authorization or macOS GUI acceptance evidence.

| Identity | Before | After |
| --- | --- | --- |
| GitHub repository | `Noswad123/homebrew-jamal-arcana` | `Noswad123/homebrew-arcana` |
| Homebrew tap | `Noswad123/jamal-arcana` | `Noswad123/arcana` |
| Example formula | `Noswad123/jamal-arcana/mw` | `Noswad123/arcana/mw` |

Keep formula short names, CLI commands, Cellar racks, `opt` paths, source-selection
state, dispatcher files, application configuration, and application IDs unchanged.
In particular, `jamal-arcana.MindWeaver` is an application identifier, not a tap
reference. The separate `Noswad123/jamal-arcana` lore repository is not renamed.

## 1. Prepare compatible consumers

Before renaming the upstream repository:

- Review and publish Djinn repair compatibility for both exact receipt identities.
  Repair must use the tap recorded in the validated receipt; it must not silently
  switch legacy installations to a destination which does not exist yet.
- Prepare the tap's manifest, Arcana homepage and stable/HEAD URLs, release
  diagnostic, formula test, and installation documentation for the new identity.
- Prepare dotfiles bootstrap changes with the migration guard. They must stop
  when the legacy tap or receipts remain, rather than pre-tap the destination.
- Keep website and documentation publication coordinated with destination
  availability. Do not apply a global replacement to historical or lore names.
- Run isolated tests. Do not use ecosystem upgrades as a rename test.

The HEAD-channel work and tap-identity migration are separate contracts. Existing
stable installations may remain stable throughout redirect-only identity checks.
The guided updater combines approved identity work with HEAD package policy;
even `self-update` has global identity checks and possible receipt/tap changes.

## 2. Record each machine's baseline

Before mutating the remote or installed tap, record:

```sh
brew --version
brew tap
brew --repo Noswad123/jamal-arcana
git -C "$(brew --repo Noswad123/jamal-arcana)" remote -v
brew list --versions
type -a arcana mw djinn
arcana source status
arcana source doctor
```

Also record installed `INSTALL_RECEIPT.json` source identities and paths for all
affected kegs (including retained versions), linked-keg and `opt` targets, and
source-state/launcher contents. On macOS include installed cask receipts. Save
any operator-owned evidence in an intentionally chosen disk-backed location;
do not overwrite receipts or copy bulk application data into temporary storage.

For the **redirect route only**, the destination tap must be absent and the old
installed remote must still name the old GitHub repository. Both taps already
present is not by itself a guided-updater blocker: it inventories both exact
identities and retained receipts. Malformed receipts, unsafe remotes, dirty taps,
stashes or local-only commits block guided preflight without changing local work.
Record source-doctor failures separately; the updater does not repair source
selections. Do not hide any inconsistent state with a reinstall.

## 3. Publish and rename once

In a coordinated publication window, make the reviewed source and compatibility
changes available and rename the GitHub repository to `homebrew-arcana`. Check
that the new repository and its `main` branch are available and that the old
repository URL redirects to the intended destination.

Do not recreate a repository at the old GitHub name: that can remove the redirect
on which existing installations rely. Do not publish conflicting self-migration
entries in `tap_migrations.json`; per-package migration maps are not a general
repository-rename declaration.

The local development checkout directory can retain its old basename until a
later deliberate move. Its Git remote may be updated after the remote rename is
verified. This is independent of the **installed tap remote**, which must remain
untouched until Homebrew has processed the redirect when choosing that route.

## Guided route: supported formula identity and package migration

After publication/review and explicit per-machine execution approval, use a
complete reviewed checkout rather than an old installed manager. Preview first:

```sh
scripts/arcana update --dry-run
```

Follow the [guided operations guide](guided-updates.md#example-usage) for
interactive execution, `--repair --yes` noninteractive approval and `--resume`
with original flags. The plan adds a missing canonical tap through normal
Homebrew trust checks, backs up and narrowly reconciles every retained legacy
formula receipt through the Tab API, verifies preservation, and ordinarily
untaps the clean legacy tap only after it owns no receipts. There is no force
untap, broad reinstall or arbitrary stable-keg selection.
Preflight also checks native cleanup effects and full prefix-link layouts,
including recorded absences. Unsupported sparse layouts stop before mutation;
do not hand-create symlinks to satisfy the gate. Native Homebrew commands retain
normal terminal prompts/progress and do not bypass trust checks.

Legacy cask receipts block **all** guided mutation before changes, including
`self-update` and `--no-casks`. Seek maintained Homebrew-version-supported
handling, or a separately reviewed manual plan preserving receipts and payloads;
this guide does not supply a magic force command. The redirect route may handle
casks only if its original prerequisites still hold and that Homebrew behavior
is verified on the target machine.

Ordinary canonical cask installs/upgrades are distinct: they support constrained,
authorized receipt transitions with version/owner/preimage proof while retaining
unrelated older histories. That does not enable legacy cask identity mutation or
establish native macOS compatibility; see the operations guide's
[validation boundary](guided-updates.md#validation-and-deployment-boundary).

## 4. Conditional alternative: let Homebrew process the redirect

The Homebrew implementation inspected during preparation supports redirect-aware
tap migration: it can move the installed checkout and update matching formula
and cask receipts without rebuilding app kegs. This behavior is version-specific,
subject to trust/policy checks, and must be verified on every target machine.

Only after the upstream redirect is ready, with the destination still absent and
the old installed remote unchanged, run a deliberate:

```sh
brew update
```

Inspect warnings as well as the exit status. Stop if security/trust policy refuses
the redirect; review that decision rather than bypassing it. Do **not**:

- Pre-tap `Noswad123/arcana` before this update.
- Rewrite the old installed tap remote to the new URL in advance.
- Run `brew untap --force`, uninstall packages, or hand-edit receipts.
- Treat `brew migrate` as a generic fix for an unchanged-name tap transfer.

An already-installed destination or already-rewritten remote can prevent the
automatic redirect identity/receipt path. In that case, retain both observations
and evaluate the guided formula route rather than repeating generic manual steps.
Unsupported states still need a specific maintained recovery plan; no alternate
bridge or cask mutation is implicitly authorized here.

## 5. Verify identity before upgrading apps

Confirm all of the following:

- `brew tap` contains `noswad123/arcana`, not `noswad123/jamal-arcana`.
- The installed checkout directory and remote use the new repository identity.
- Actual retained-keg and cask receipt `source.tap` and relevant `source.path`
  fields migrated. Receipt warnings require follow-up; do not infer this from
  `brew info`'s current formula tap alone.
- App keg versions, payloads, and `opt` targets match the baseline: a tap rename
  itself does not need an ecosystem-wide rebuild.
- Source selections, launcher contents, dispatcher identities, and dev payloads
  remain unchanged. Existing processes do not need a rename-triggered restart.

## 6. Bootstrap the installed manager

Homebrew receipt migration does not rewrite Arcana's installed `tools.yaml`.
**Do not run an old installed `arcana update` yet**: its old manifest can cause it
to re-add the legacy tap before refreshing itself.

For the redirect route, use the reviewed checkout, whose manifest names the new
tap, only after step 5 and explicitly approved bootstrap execution. Preview first:

```sh
scripts/arcana self-update --dry-run
# Mutating, only after approval (type yes for interactive repairs):
scripts/arcana self-update
arcana list
arcana source status
arcana source doctor
arcana update --dry-run
```

The mutating command scopes package work to the manager and can perform the
stable-to-HEAD migration, but still checks global state and may reconcile identity
before package work. It does not automatically re-execute; use the refreshed code
on the next invocation. Check its retention/recovery messages.
`arcana list` must report `Noswad123/arcana`. Verify that the installed manifest
also names the new tap and that the public launcher resolves to the expected
manager. Do not rely solely on a successful source-checkout invocation.

Only after this acceptance should an approved `arcana update` fetch or rebuild
other apps. GUI casks remain versioned-release packages. Review the
[update contract](../../README.md#update-behavior) for channel and restart limits.

## Recovery boundaries

There is no blanket automated rollback across GitHub identity, tap directories,
package receipts, and installed manager contents. Preserve the original kegs and
source selections, stop at the failed phase, and diagnose its warnings before
further mutation. Do not use broad reinstalls, force linking, receipt edits, or
another repository rename merely to suppress an inconsistent intermediate state.

The guided route records durable intents, receipt preimages and verified
postconditions in its private prefix-specific journal. Resume only with the same
command and original scope flags, using the verified installed manager after a
handoff. It validates exact state and refuses uncertain interrupted operations.
Handoff binds remaining identity repairs as well as package metadata; inherited
`--yes` cannot authorize newly discovered retirement/reconciliation work. Explicit
manual resume with `--repair --yes` can approve a freshly reviewed supported plan.
Package success requires durable zero-exit command evidence plus verified
postconditions, not merely a linked HEAD. Changed install state without that
evidence is compensated/refused; exact no-partial retries can be supported.
See [journal and interrupted work](guided-updates.md#durable-journal-and-interrupted-work).
There is no `--rollback` command: verified compensating HEAD-build recovery
restores exact observed links only when safe, not tap history or dependencies.
Unknown partial HEAD kegs remain evidence, without automatic retry, activation
or deletion. Preserve the reported journal and stop for review when refused.

Preserve any installed tap's user-owned dirty changes separately from the
development clone. A clone's cleanliness or uncommitted work does not describe
or repair installed tap state. Checkout preparation does not deploy guards to an
older installed Arcana. No deployment is recorded
by this runbook; publishing, reviewed checkout bootstrap and machine acceptance
each require explicit execution approval. Do not switch sources or restart apps
as rename recovery; any later source-selection change needs separate consent.

If only publication is delayed, keep using the existing installed tap/manager and
do not apply the new bootstrap configuration. Source preparation is reversible
without changing installed state.
