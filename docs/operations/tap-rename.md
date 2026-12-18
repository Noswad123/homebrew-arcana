# Rename the Arcana tap

## Scope and deployment gate

This is the prepared procedure, **not a record of a completed migration**.
Source changes alone do not rename GitHub, move an installed tap, reconcile
receipts, or replace installed Arcana. Publication, repository rename, and each
machine's cutover require separate execution and verification.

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
stable installations may remain stable throughout the identity checks.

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

The destination tap must be **absent**, and the old installed tap's remote must
still name the old GitHub repository. If both taps exist, receipts are malformed,
the tap checkout is dirty, or source doctor has pre-existing failures, stop and
resolve that specific state before proceeding. Do not hide it with a reinstall.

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
untouched until Homebrew has processed the redirect.

## 4. Let Homebrew process the redirect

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
automatic identity/receipt path. In that case, retain both observations and plan
a specific recovery. A separate old-tap bridge may be appropriate for other
Homebrew versions, but is not implemented or implicitly authorized by this guide.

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

Use the reviewed checkout, whose manifest names the new tap, only after step 5:

```sh
./scripts/arcana self-update
arcana list
arcana source status
arcana source doctor
arcana update --dry-run
```

The first command changes only the manager package, but can perform the separately
documented stable-to-HEAD migration. Check its retention/recovery messages.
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

If only publication is delayed, keep using the existing installed tap/manager and
do not apply the new bootstrap configuration. Source preparation is reversible
without changing installed state.
