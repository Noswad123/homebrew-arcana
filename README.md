# Homebrew Arcana

Homebrew tap for Jamal Arcana tools.

The canonical tap is `Noswad123/arcana` (`homebrew-arcana` on GitHub).
Existing `Noswad123/jamal-arcana` installations require a per-machine migration;
the repository rename does not update installed package state by itself. See the
[tap rename runbook](docs/operations/tap-rename.md) before adding the new tap.
For supported formula identity repair, approvals and interrupted work, use
[guided updates and recovery](docs/operations/guided-updates.md).

This tap supports macOS Homebrew and personal Linuxbrew installs. On Linux,
`arcana` installs formulae and automatically skips macOS-only casks.

The update policy is latest pushed upstream `main` via Homebrew HEAD for all ten
required CLI formulae, including Arcana. Updating a checkout does not update an
installed Arcana. See [Update behavior](#update-behavior) for bootstrap, migration,
and compatibility boundaries.

## Install

Arcana requires Ruby 3.1 or newer. The shell entrypoint uses a compatible Ruby on
PATH, or bootstraps through Homebrew's Ruby when PATH selects an older interpreter
(such as macOS's system Ruby). Keep `brew` on PATH for that fallback. This selects
an interpreter without updating Arcana packages or taps; Homebrew may provision
its portable Ruby and update runtime caches if needed. See the
[runtime bootstrap](docs/operations/guided-updates.md#ruby-runtime-bootstrap) notes.

On a fresh install, bootstrap Arcana and manage the ecosystem from this repo's
manifest. For an existing stable Arcana, use the bootstrap guidance under
[Update behavior](#update-behavior) instead of installing HEAD over it:

```bash
brew install --HEAD Noswad123/arcana/arcana
arcana install
arcana update
```

On Linux, install Homebrew/Linuxbrew first, then run the same commands. The native
MindWeaver app cask and optional GUI casks are macOS-only and are skipped
automatically; use `--no-casks` to explicitly exclude casks in dry runs or scripts.
Numen is available on Linux, but its graphical runtime needs the desktop libraries
and backend support described in [Numen previews](#yggdrasil-and-numen-previews).

### Bootstrap a Linux machine

Install Linuxbrew/Homebrew:

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

Load Homebrew into the current shell and add the same line to your shell startup
file, such as `~/.zshrc` or `~/.bashrc`:

```bash
eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
```

For a no-sudo, user-local install, use `~/.linuxbrew` instead:

```bash
mkdir -p "$HOME/.linuxbrew" "$HOME/.linuxbrew/bin"
git clone https://github.com/Homebrew/brew "$HOME/.linuxbrew/Homebrew"
ln -sf ../Homebrew/bin/brew "$HOME/.linuxbrew/bin/brew"
eval "$($HOME/.linuxbrew/bin/brew shellenv)"
```

Then install Arcana and the managed CLI tools:

```bash
brew install --HEAD Noswad123/arcana/arcana
arcana install
```

Check the install and update later:

```bash
arcana doctor
arcana update
```

Preview the Linux plan without changing anything:

```bash
arcana install --dry-run
arcana update --dry-run
```

Canonical `arcana update` preflights the full plan before mutation and handles
Arcana first. A changed, verified manager bundle hands off through its stable
`opt` entrypoint with `--resume` and preserved options. Changed plans need renewed
approval. Standalone `arcana self-update` does not automatically re-execute; use
the refreshed command on the next invocation.

Preview changes before running them:

```bash
arcana update --dry-run
```

Refresh only the global Arcana command:

```bash
arcana self-update
```

Check that `tools.yaml`, `Formula/`, and `Casks/` are in sync:

```bash
arcana doctor
```

`doctor` also reports missing packages, HEAD-tracking formulae, stable installs
that need migration, and outdated casks. HEAD tracking means a fetch/check on
each `arcana update`, not a guarantee that a build is needed every time.
`doctor` is not the guided updater's global preflight gate.

The current checkout supports read-only upstream/peer metadata validation via
`./scripts/arcana doctor --watch` and bounded collection/last-run tracking via
`./scripts/arcana check`. See [watch configuration](docs/guides/watch-configuration.md)
and [project checks](docs/guides/project-checks.md). New collection scopes default
to January 1, 2025 UTC unless `--since` overrides it; existing saved ranges require
an explicit earlier backfill. Active checks automatically
stash dated Markdown [changelog archives](docs/guides/changelog-archives.md)
after committing collection facts/checkpoints; `./scripts/arcana export` regenerates
them offline from stored facts. Arcana does not analyze changes, infer feature
gaps, track review/opportunities, or create tickets; an external user/agent owns that work.
The enabled [source coverage map](docs/guides/watch-configuration.md#edit-the-existing-manifest)
includes upstreams/imports and documented cross-app inspiration. Inspect `doctor --watch` before collection: only
selected enabled sources fetch, and this destination change does not toggle flags.
Archives target `${NOTES_DIR}/Projects/software-projects/jamal-arcana/planning/changelogs`
among the Darkness project tickets. Manually Git-tracked Markdown can be cloned or
pulled and read on another dev machine without Arcana, export or refetch; Git does
not transfer collection checkpoints. Use one collecting host and pause it before
Git replaces archive files. Disabled checks create no files or network traffic. Check JSON
and export JSON are status/path/count summaries, not raw changelog packets. Installed
use requires explicit publication and refresh; checkout edits do not update an
already-installed manager. Offline regressions passed, and existing collected facts
were exported to the notes repository without refetching; canonical tickets record
verification and acceptance. No scheduler is
configured. Installed macOS/Homebrew runtime verification is not claimed.

Or install tools individually (initial installs, after the HEAD formulae are
published; use Arcana for existing stable-to-HEAD migrations):

```bash
brew tap Noswad123/arcana
brew install --HEAD arcana
brew install --HEAD coven
brew install --HEAD djinn
brew install --HEAD kitsune
brew install --HEAD mw
brew install --HEAD numen
brew install --HEAD wisp
brew install --HEAD waystone
brew install --HEAD wyrm
brew install --HEAD yggdrasil # provides the ygg command
brew install --cask mind-weaver
```

Or install directly:

```bash
brew install --HEAD Noswad123/arcana/arcana
brew install --HEAD Noswad123/arcana/coven
brew install --HEAD Noswad123/arcana/djinn
brew install --HEAD Noswad123/arcana/kitsune
brew install --HEAD Noswad123/arcana/mw
brew install --HEAD Noswad123/arcana/numen
brew install --HEAD Noswad123/arcana/wisp
brew install --HEAD Noswad123/arcana/waystone
brew install --HEAD Noswad123/arcana/wyrm
brew install --HEAD Noswad123/arcana/yggdrasil # provides the ygg command
brew install --cask Noswad123/arcana/mind-weaver
```

## Formulae

- `arcana` — install and update the Jamal Arcana Homebrew ecosystem
- `coven` — create and operate magic-themed multi-agent workspaces backed by kitsune
- `djinn` — local-first companion for OpenCode and other AI coding agents
- `kitsune` — composable multiplexer kits for named working sessions
- `mw` — local-first notes and todos CLI
- `numen` — event-driven desktop familiar (macOS/Linux; launched manually)
- `wisp` — native passive Palette and floating terminal utility surfaces
- `waystone` — save, fuzzy-pick, copy, and open frequently used paths
- `wyrm` — dragon-hoard terminal file manager for local files
- `yggdrasil` — share private files across Git worktrees with local history; command: `ygg`

## Casks

- `mind-weaver` — native macOS app shell for MindWeaver

Casks are macOS-only and do not support HEAD. `MindWeaver.app` stays on versioned
release artifacts; the CLI HEAD policy does not move the GUI to `main`.
Linuxbrew installs platform-supported formulae from this manifest, including Numen.
Numen's graphical backend and compositor determine its available desktop features;
Linux availability does not imply macOS feature parity.

## Yggdrasil and Numen previews

Both formulae retain the tap's `0.1.0-dev` stable package baseline; Arcana-managed
installs use explicit HEAD on upstream `main` and fetch-check it on every update.
There is no tagged release implied by that version. They build published source,
not uncommitted sibling checkouts or local-only commits.
The installed feature set depends on the source published to upstream `main`;
editing this tap or a sibling checkout does not publish upstream changes.
Neither upstream currently declares a project license; these formulae do not
invent one. Resolve code/artwork redistribution permissions before publishing
bottles or redistributing artifacts.

Yggdrasil builds with Go and installs **`ygg`**, with Git as a runtime dependency.
Installation does not initialize private stores or install Git hooks:

```bash
ygg help
ygg hooks help
```

Numen builds with Rust and embeds its artwork in the executable. Installation
does not launch Numen, register an OS service, or enable autostart. This is
distinct from the graphical runtime service used after an explicit launch:

```bash
numen check-assets # headless validation of the embedded artwork
numen              # open one unattached familiar; reuse or bootstrap detached service
numen run          # foreground alternative in a graphical macOS/Linux session
```

On Linux, auto mode prefers supported native Wayland layer-shell and otherwise
uses ordinary Wayland/X11 windows. Layer-shell uses CPU rendering; ordinary
windows also need a working graphics stack. Desktop runtime libraries are
system-provided. See the [upstream Linux guide](https://github.com/Noswad123/numen#linux-build-run-and-limitations)
for prerequisites and backend-specific menus, placement and limitations. The
headless package test checks version and embedded assets, not graphical readiness.

## Wisp native Palette

Wisp packages `wisp-hint-macos` on macOS, built with `swiftc` and the Cocoa SDK
from Apple Command Line Tools; full Xcode is not required. Linux installs the
executable `wisp-hint-linux` script unchanged, using system `/usr/bin/python3`.
The Linux native Wayland helper additionally needs distro-provided PyGObject,
Pycairo, GTK 3 and gtk-layer-shell, not packages for Homebrew Python.
`wisp doctor` checks Linux helper imports without opening a panel, but does not
check the display or establish compositor readiness. It can also ping an existing
Wisp daemon; it is not a purely static configuration check.

`wisp palette [show|close|text]` controls the native passive Palette. The window
manager/compositor owns Option+Space (Alt+Space) bindings and prefix mode;
showing Palette alone does not capture keys or enter mode. `wisp menu` is the
explicit optional Kitty/fzf terminal interface. Both share the action catalog
at `~/.config/wisp/actions.toml`; native Palette does not need Kitty or fzf.

Installation does not modify the action catalog or window manager configuration,
generate/load bindings, register autostart, or launch the native helper.

## Select dev or Homebrew executables

Arcana can select the executable source independently of installation and updates:

```bash
arcana source use dev numen
arcana source use brew numen wisp coven
arcana source use brew --all --dry-run
arcana source use brew --all
arcana source use dev --all
arcana source status
arcana source doctor
```

These commands require the source-selection version of Arcana. While developing
this checkout, use `./scripts/arcana source ...`; editing the checkout does not
update an already-installed Arcana or publish a new Homebrew package.

### Selection contract

- Supply one or more app IDs, **or** `--all`, never both. Omitting both is an
  error. `ygg` is also accepted as an alias for app ID `yggdrasil`.
- `--all` expands to every platform-supported formula with a `sources` bundle
  in `tools.yaml`, not just installed apps. Initially these are Coven, Djinn,
  Kitsune, mw, Numen (macOS/Linux), Waystone, Wisp, Wyrm, and Yggdrasil. Arcana itself,
  native `.app` casks, and optional third-party dependencies are not switched.
- All requested commands, required helpers, and launcher conflicts are checked
  before publication. A missing payload fails the **whole selection**; nothing
  is silently skipped or switched to another source.
- The complete selection is committed through one locked, atomic state-file
  replacement, preserving apps not named in the command. `--all` records the
  current set; it does not establish a default for future registry additions.
- `--dry-run` performs the same preflight without writing state, locks, runtimes,
  or launchers. It can still query `brew --prefix` for a brew selection.
- Selection never installs, builds, updates, launches, or restarts an app. It
  affects **new invocations only**. Existing services and workspaces keep their
  current builds and endpoints until explicitly restarted or handed off.

After interpreter startup, `status` and `doctor` are read-only and never invoke
Homebrew or application payloads. The shell runtime fallback described above can
invoke `brew ruby` before command dispatch when PATH has no compatible Ruby.
They show selections, targets, required helpers, and launcher/runtime
health; they exit nonzero for unhealthy selections. Unselected apps are
informational. These checks establish file-level readiness, not protocol or
running-service compatibility.

### Stable launchers and payload locations

On successful selection, Arcana provisions permanent command launchers in the
configured managed directory (default `~/.local/bin` for compatibility). They read
explicit selection state and execute the selected target
directly, preserving arguments, working directory, environment, stdio, exit
status, and normal `exec` signal behavior. They do not search PATH, run `brew`,
or fall back when a target disappears. Runtime code is copied into user-owned
state, so removing the source checkout or upgrading Arcana does not remove it.
Arcana's launchers use an absolute Ruby interpreter; Homebrew Ruby uses its
stable `opt` path when available rather than a version-pinned Cellar path.
Existing launchers retain their interpreter when management runs under a different
Ruby. Diagnostics check that interpreter's file/executable readiness without
running it; they do not prove Ruby version or application compatibility.

Payload layout:

```text
public entrypoint: <managed-bin>/<command>
dev payload:       ~/.local/libexec/arcana-dev/<app>/bin/<command>
brew payload:      <brew-prefix>/opt/<installed-formula>/bin/<command>
selection state:   ${XDG_STATE_HOME:-~/.local/state}/arcana/sources.json
```

The dev app directory uses the app ID, e.g. `yggdrasil/bin/ygg`. Djinn's `djinn`
and `djinn-ui` commands switch as one bundle. Wisp's platform-specific native
helper is validated with Wisp. `DJINN_UI_BIN` and `WISP_HINT_HELPER` bind companion
launches to the selected payload unless the caller explicitly supplied those
variables (an explicitly empty value also counts as an override).

Override roots when selecting an already-installed payload:

```bash
arcana source use dev numen wisp --dev-root /absolute/path/to/dev-payloads
arcana source use brew --all --brew-prefix /opt/homebrew
```

Without `--brew-prefix`, only the management command queries `brew --prefix`;
the resolved prefix is saved in the selection. Brew targets use formula `opt`
paths and remain valid across Cellar version changes. `--dev-root` is the parent
of per-app directories, not a checkout or an individual app's `bin` directory.
Root overrides apply to the current selection, not to later `use` commands.
Persist a separate managed directory when legacy executables must remain at
their existing paths for active sessions. Create
`${XDG_CONFIG_HOME:-~/.config}/arcana/config.json` with an absolute, normalized
path (no shell variables or `~` expansion):

```json
{
  "version": 1,
  "source_bin_dir": "/Users/you/.local/share/arcana/bin"
}
```

Put that directory before `~/.local/bin`, Cargo, Go, and Homebrew in PATH and point
desktop bindings at it. Selection can then adopt every app without renaming
legacy binaries still mapped by running processes. Existing sessions keep their
original binary/socket affinity; cleanup can wait until they exit naturally.

`ARCANA_BIN_DIR` overrides this preference for a single invocation; without either
setting, the default remains `~/.local/bin`. Present configuration is validated
even when overridden. Missing configuration is not created by diagnostics or
selection. Changing the directory does not delete old launchers. Static launchers
read only selection state, not this preference, so compatible old entrypoints
can continue to work while management targets the new directory.

### Existing installations and migration boundaries

**Existing files and symlinks are never overwritten**, including broken symlinks.
Only launchers with the exact Arcana body and a valid absolute interpreter
shebang can be reused; the interpreter must still be an executable file but need
not match management's Ruby. There is deliberately no
`--force`: preview the operation, preserve existing files, and resolve conflicts
explicitly before retrying. Invalid or unsupported state is also refused rather
than replaced.

Before adopting a dev app, redirect its installer to the separate payload
directory and preserve all required companion files. For example, from the
appropriate source checkout:

```bash
# Numen: cargo install places the executable in <root>/bin.
cargo install --path . --locked --root "$HOME/.local/libexec/arcana-dev/numen"

# Wisp: install its executable and matching platform helper together.
make install INSTALL_DIR="$HOME/.local/libexec/arcana-dev/wisp/bin"

# Djinn: install both the CLI and UI.
make install INSTALL_DIR="$HOME/.local/libexec/arcana-dev/djinn/bin"
```

Coordinated source-checkout changes move the suite's current dev installer
defaults into these isolated destinations. Published or older checkouts can still
default to `~/.local/bin`: inspect them before installing, since they could replace
the launcher. Explicit destination overrides remain supported. Automated legacy
adoption is not part of the public `source use` command. Resource-bearing apps
such as Coven need their full resource layout; linking only its native executable
into a payload `bin` does not install the bundled examples.

Shell PATH must put the managed launcher directory ahead of Cargo/Homebrew and
other payload directories. GUI shortcuts should invoke the absolute public
launcher path. Directly invoking a checkout, `opt`, or Cellar executable bypasses
selection intentionally.

Existing generated configs are **not rewritten**. In particular, Numen's Wisp
action can still contain the executable captured when it was generated, and
Coven callbacks can contain implementation-specific paths. Migrate durable
actions to the public launcher after checking their arguments and socket intent.
The dispatcher supplies app-specific `ARCANA_PUBLIC_COVEN` and
`ARCANA_PUBLIC_NUMEN` identities. Updated producer checkouts consume those hints;
Numen also supports an explicit `wisp-action --executable ABS` override. Older
installed payloads do not gain this behavior merely by changing selection and
must be refreshed before relying on it. Internal same-build spawning and
session-bound binary/socket references retain their implementation affinity.

Selection publication is atomic, but initial launcher provisioning spans multiple
directories and is not a filesystem-wide transaction. Ordinary publication errors
preserve the prior selection and remove newly created owned files; directories
and the lock may remain. A process crash can leave unselected launchers or copied
runtimes; inspect with `source doctor` and retry after resolving any conflict.

To stop using selection without deleting anything, invoke the desired payload
directly. Restoring the previous launcher files is a manual migration; no removal
or automatic daemon management is performed.

Run the isolated source-selection regressions without installing or launching
real tools:

```bash
ruby test/arcana_source_test.rb
```

### Coven integration routes

The public `coven` command follows Arcana source selection. Workspace callbacks
can retain that public identity through `COVEN_COMMAND` or `ARCANA_PUBLIC_COVEN`.
With compatible Kitsune, source-only Coven integration is opt-in: startup
discovery invokes the intended public command and pins the selected native payload
returned by `coven doctor status --json`. Public discovery and callbacks do not
make the dispatcher script the native runtime/reporter executable.

Explicit runtime configurations and advanced receipt-managed setup retain their
recorded executable and state root. Package installation and source selection do
not rewrite those pins, install provider hooks, or restart applications. Follow
the [upstream integration and guarded handoff guide](https://github.com/Noswad123/coven/blob/main/docs/guides/NORMAL_AGENT_WORKFLOW.md)
before changing managed routes; do not replace paths in receipts or generated
configuration by hand. After activating or changing the route, restart Kitsune
and open new panes or reload affected providers as required by the integration.

## Update behavior

### Overview

Arcana manages all ten required CLI formulae through Homebrew HEAD: `arcana`,
`coven`, `djinn`, `kitsune`, `mw`, `numen` (macOS/Linux), `waystone`, `wisp`,
`wyrm`, and `yggdrasil` (`ygg`). **Latest** means pushed upstream `main` at fetch
time, not a dirty checkout or a local-only commit. Stable release/snapshot specs
remain available for direct Homebrew use and compatibility review; Arcana-managed
installs select HEAD instead. This does not promise release stability or API parity.

### API / Interfaces

Each required CLI entry in `tools.yaml` uses `update_channel: head`, paired with
an explicit `head` spec on branch `main` in its formula, including Arcana itself.
The old `reinstall_on_update` flags are not the refresh policy. `arcana install`
installs missing tools or migrates linked stable installs; `arcana update` also
fetch-checks existing HEAD installs. `arcana self-update` scopes this to Arcana.
Use `--dry-run` to preview, `--no-casks` to exclude casks, and
`--include-optional` to include optional helpers.

For the canonical manifest, stable/unlinked migrations and legacy identity repair
require interactive confirmation (type `yes`) or **both `--repair --yes`**
noninteractively. `--resume` validates unfinished journaled work with the original
scope flags; it does not force recovery. Custom registries retain legacy behavior
and reject all three guided repair/approval/resume flags. The authoritative
procedure is [guided updates and recovery](docs/operations/guided-updates.md).

`mind-weaver` remains a macOS versioned-release cask: Homebrew casks have no HEAD
mode. Optional Neovim, Kitty, and Aerospace keep their existing update channels;
neither these helpers nor transitive dependencies are forced to upstream `main`.

### Data Flow

1. Read-only global preflight checks physically installed tap checkouts for local
   work/upstream blockers and Arcana remotes (virtual/API core needs no checkout),
   plus actual retained receipts, full native link layouts, cleanup safety and
   HEAD metadata. Unsupported sparse layouts block; do not hand-fix symlinks.
   Display the full plan; `--dry-run` exits without journal/state writes.
2. After required approval and journal creation, establish canonical identity,
   reconcile supported same-name legacy formula receipts and retire only the
   clean unused legacy tap. Legacy cask receipts block before any changes.
3. `update`/`self-update` explicitly run `brew update`, then re-preflight and seek
   changed-plan approval. `install` omits this metadata update.
4. Preview dependencies, then manage Arcana first. `update`/`install` hand changed
   verified manager bundles to installed code with journal-backed `--resume`.
   Handoff approval binds remaining identity work as well as package metadata;
   inherited `--yes` cannot silently approve new tap/receipt repairs.
5. Install missing/unlinked HEAD formulae, migrate approved linked stable kegs
   (including multiple retained stable versions with exact observed links), and
   refresh linked HEAD with `brew upgrade --fetch-HEAD` on every update. Retain
   original kegs; never guess which unlinked stable version to activate.
6. Install/upgrade requested casks and optional packages on their existing
   channels. Canonical cask upgrades verify constrained receipt transitions with
   version/owner/preimage proof, retaining unrelated older histories; legacy cask
   identity mutation remains unsupported. Verify each step and stop at the first
   failure.

Ordinary `brew upgrade` does not always fetch HEAD. `--fetch-HEAD` makes the
upstream check explicit; it does not force a rebuild when upstream is unchanged.
`brew install --HEAD` is an initial-install command, not a safe substitute for
migrating a currently linked stable keg. Arcana handles that migration.

Package commands receive scoped `HOMEBREW_NO_INSTALL_CLEANUP=1`,
`HOMEBREW_NO_AUTO_UPDATE=1`, and `HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1`.
They retain old kegs and avoid incidental auto-update/dependent checks; they do
not replace the manager's explicit `brew update` or disable dependency resolution.
The policy does not export these settings globally or run automatic cleanup.
Native Homebrew mutations inherit terminal and standard streams for normal trust
prompts and live progress, without trust bypasses; queries/helper transport remain
bounded. See the guide for the trusted prefix-group co-owner permission model.

### Edge Cases

Stable-to-HEAD migration is **not atomic**. Homebrew prefix command links are
unavailable during the build after unlinking; stable `opt`-based launchers usually
keep targeting the old keg until installation finishes. This is not a guarantee
of uninterrupted availability. Arcana does not implement a custom link swap.
If a HEAD build or verification fails, verified compensation uses Homebrew's
native `Keg` APIs to restore exact observed full prefix links (including absences),
opt targets and aliases only when current state and receipts permit it. There is
no `--rollback` CLI. Unknown
partial HEAD kegs remain as evidence; they are not automatically retried,
activated or deleted. Unsupported recovery needs manual inspection.
Metadata failures or missing HEAD specs fail closed, not as missing installs.

Canonical guided workflows stop on the first failure and retain durable journal
evidence. Resume requires exact recorded pre/postconditions, not a blind replay;
interrupted metadata updates and uncertain builds can require maintained manual
handling. Dry runs report plans, not completed successes or build validation.
Package completion requires durable `command_succeeded`/zero-exit evidence and
verified postconditions, not a linked HEAD alone. Interrupted installs without
success evidence are compensated/refused if state changed; exact no-partial retry
can be supported through resume. Uncertain HEAD refreshes remain conservative.

There is no Arcana-issued uninstall/reinstall refresh under the HEAD policy.
Failed package operations are not automatically retried later in the same update.
Build/dependency changes and tap updates are not a suite-wide transaction.

Updates refresh Homebrew payloads independently of `source use dev|brew`.
They do not change source selections, rebuild dev payloads, or start/restart
apps. New CLI invocations selected for brew follow the changed `opt` target;
dev-selected invocations remain dev. Existing processes retain their current
builds until explicitly restarted or handed off. The atomic source-selection
state publication described above does not make package migration atomic.

### Example usage

After the coordinated policy and formulae are published:

```bash
arcana update --dry-run
arcana update
arcana source status
# Manual refresh of an already-linked HEAD install:
brew upgrade --fetch-HEAD Noswad123/arcana/wisp
```

**Bootstrap an older installed Arcana carefully.** It cannot acquire these guards
from edits to a separate local checkout. Publish and review the coordinated tap
changes first, including required HEAD specs and packaged updater modules. From
a complete reviewed checkout, preview first; mutating execution requires explicit
approval, not merely following this documentation:

```bash
scripts/arcana self-update --dry-run
# Only after explicit approval; interactive repairs require typing yes:
scripts/arcana self-update
arcana update --dry-run
arcana update
```

An explicit, reviewed deployment to Homebrew's installed tap is an alternative
bootstrap route. Neither route is performed or implied by this documentation;
do not run the old manager's destructive refresh path to bootstrap the new one.
Global identity repair can occur even during `self-update`; see the operations
guide for deployment gates, journal recovery and unsupported legacy casks.

### Related files

- `tools.yaml` — required update channels, platforms, and source bundles.
- `Formula/*.rb` — HEAD `main` specs alongside stable release/snapshot specs.
- `scripts/arcana` — CLI dispatch; custom registries retain the legacy updater.
- `scripts/arcana-update.rb`, `scripts/arcana-brew-helper.rb` — guided workflow,
  journal/handoff, read-only inventory and native receipt/link adapter.
- `scripts/arcana-source.rb`, `scripts/arcana-dispatch.rb` — independent source selection.
- `Casks/mind-weaver.rb` — versioned macOS app and CLI dependency.
- `test/arcana_test.rb`, `tests/test_*_packaging.py` — fake-Homebrew and packaging regressions.
- `test/arcana_update_test.rb`, `test/arcana_brew_helper_test.rb` — isolated guided
  workflow and Homebrew adapter regressions; not live deployment acceptance.
- [CLI dispatch tests](test/arcana_update_cli_test.rb) and
  [native-process/PTY backend tests](test/arcana_update_backend_test.rb).

The isolated Ruby standard-library tests use fake Homebrew to cover HEAD checks
with empty outdated output, retained-keg migration/rollback, fail-closed metadata,
scoped package environment, and one-time self-refresh/reentry. To run separately:

```bash
ruby test/arcana_test.rb
```

### MindWeaver Rust CLI packaging

`mw` now builds the Rust CLI from workspace package `crates/mw` with Homebrew's
locked Cargo arguments. The retained stable source is the immutable upstream commit
`bd5c44065058ea73d3ca9886c4c7bb28c910e7b5`, verified by its archive SHA256, rather
than the old Go `v0.1.3` source. Arcana-managed HEAD instead builds upstream
`main`. The pinned source requires Rust 1.89+ and bundles SQLite; the formula
supplies Rust as a build dependency.

The stable Homebrew package is **`0.1.3_3`**: `0.1.3` preserves the previous package
baseline, while `revision 3` adds clean dashboard/sidecar support and archive V2
on top of task-safety-v1. This does **not** claim an upstream Rust `v0.1.3` release.
The pinned Rust crate currently reports **`mw 0.1.0`**, independently of Homebrew's package
version. Its help identifies it as the Rust port.

Arcana's `update_channel: head` migrates a linked stable `mw` to HEAD and then
runs `brew upgrade --fetch-HEAD Noswad123/arcana/mw` on every update;
rebuilding the immutable snapshot would not fetch newer code. For users who
deliberately keep the stable spec outside Arcana's HEAD policy, a source
commit/checksum change at the same package baseline must increment `revision`.
A later upstream release should use its real tag/version and reset the packaging
revision; the release helper removes the old revision when rewriting a formula
for a new tag. Stable packaging versions and the upstream CLI's reported version
are separate from HEAD freshness.

**This is a Rust migration preview, not complete Go CLI parity.** The old Go
package provides Hive Sync (`mw sync`), including remote push/pull, diagnostics,
conflicts, and token management. This pinned Rust source does not implement that
command. Do not upgrade a workflow that depends on Hive Sync until an explicit
migration/support decision has been made; package caveats warn about the removal.
`mw seal`/`mw notes sync` only run the local notes pipeline and are not remote-sync
replacements. No silent fallback to the old Go binary is provided. Review other
existing automation against the Rust CLI help before opting into this preview.

**API compatibility is separate from installation.** This commit supports
`mw config json`, schema JSON discovery, `mw todos snapshot --json`, and the
task-safety-v1 mutation protocol. The package test checks the snapshot JSON
endpoint against empty fixture notes, previews the clean dashboard format without
writes, then creates and checks a fixture-only dashboard/sidecar pair and exercises
checkbox writeback without initializing a database. A separate fixture-only
database is then used to ingest ticket notes and check valid content and a
missing-status failure, including nonzero checked-note counts. All paths point
into the isolated test directory; it does not read user notes. This verifies
the required capabilities, not every integration workflow.
Keep the safety flag in editor invocations: it makes older engines fail closed.
Installing the CLI does not copy or initialize your notes.

**Existing inline dashboards are not converted automatically.** New dashboards
use readable Markdown plus an adjacent `.FILENAME.mw.json` sidecar. Track and back
up the pair together; do not delete the sidecar or the reserved generation field.
Preview existing-dashboard conversion with `mw todos dashboard plan --json`.
Review pending checkbox intent and the plan's external-V1-archive policy before
explicitly committing a conversion; installation does not authorize that step.
Clean-dashboard archive operations use V2 and require compatible editor adapters
and a separate V2 ledger rather than appending to frozen V1 history. See upstream
`docs/dashboard-sidecar.md` for conversion, review confirmation, and recovery.

Once the HEAD formula is published and `mw` is already installed and linked as
HEAD, refresh **only MindWeaver** and verify the same launcher used by editor
integrations. For an existing stable install, use the manager's migration flow
above first, not a blind `brew install --HEAD` over the linked stable keg.

```bash
brew update
HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 \
  brew upgrade --fetch-HEAD Noswad123/arcana/mw
~/.local/share/arcana/bin/mw todos sync --help
~/.local/share/arcana/bin/mw todos dashboard --help
```

When Arcana selects the Homebrew source, that help must list
`--require-task-safety-v1`, and dashboard help must list `plan`, `commit`, and
`recover`. This manual refresh of an existing HEAD install does not require a
suite-wide `arcana update`. HEAD can move beyond the pinned compatibility
baseline; verify the installed API rather than inferring it from a package version.

Validate this checkout without installing tools or publishing releases:

```bash
python3 -B -m unittest discover -s tests -p 'test_*.py'
ruby -c Formula/mw.rb
ruby -x -c scripts/arcana
```

The packaging regressions check the retained stable source pin, explicit HEAD
`main` specs and manifest policy, Rust build, and revision reset for future
releases using mocks and temporary files. The fake-Homebrew manager suite covers
HEAD fetches independently of ordinary outdated selection. These are test
descriptions, not a claim that the coordinated changes have passed validation.
Do not run `scripts/release` merely to apply this migration: its normal workflow
creates/pushes upstream tags and commits/pushes tap changes. A newly cloned tap
checkout is also separate from Homebrew's installed tap; editing it alone does
not replace the installed `mw` binary or change what `arcana update` currently
sees.

## MindWeaver native app dependency strategy

The native MindWeaver macOS app is a SwiftUI shell around the `mw` engine.
Homebrew should provide the required CLI dependency instead of the
app bundling its own copy:

These standalone dependency examples use Homebrew's retained stable specs.
Arcana-managed CLI installs use the HEAD policy above; the app and optional
third-party helpers do not change channels.

```bash
brew install Noswad123/arcana/mw
```

Optional external-editing helpers can improve the raw Markdown workflow, but the
app must continue to work without them:

```bash
brew install Noswad123/arcana/wisp
brew install neovim
brew install --cask kitty
brew install --cask nikitabobko/tap/aerospace
```

Expected fallback order in the app:

1. `wisp nvim <file>` when `wisp`, `nvim`, `kitty`, and `aerospace` are all available.
2. `kitty --detach nvim <file>` when `kitty` and `nvim` are available.
3. Terminal.app running `nvim <file>` when only `nvim` is available.
4. GUI `$VISUAL`/`$EDITOR` commands such as `code`, `cursor`, `subl`, `mate`, `bbedit`, or `zed`.
5. TextEdit via `open -e <file>` as the safe default.

The native app cask declares `mw` as its required formula dependency and leaves
`wisp`, `neovim`, `kitty`, and `aerospace` as documented optional enhancements.
The CLI formula's migration to Rust is not proof of Swift app protocol parity;
test the app's workflows separately on macOS before relying on the new engine.

The cask expects a release ZIP named with this convention:

```text
MindWeaver-<version>.zip
```

uploaded to the Swift app repository release:

```text
https://github.com/Noswad123/mind-weaver-swift/releases/tag/v<version>
```

For example:

```text
https://github.com/Noswad123/mind-weaver-swift/releases/download/v0.1.0/MindWeaver-0.1.0.zip
```

The release helper computes the ZIP checksum and updates `Casks/mind-weaver.rb`.

## Release formulae and casks

Use the release helper from this tap repo. It defaults to executing a patch
bump for every formula:

```bash
scripts/release
```

Preview the workflow without changing anything:

```bash
scripts/release --dry-run
```

Control the version part with `-p`:

```bash
scripts/release -p minor
scripts/release -p major
```

Release only one tool:

```bash
scripts/release -t wisp
```

`-t` is an alias for `--tool`, and may be repeated or comma-separated.

### Normal MindWeaver app cask release

For future MindWeaver app releases, the expected flow is:

1. Archive/export `MindWeaver.app` from Xcode.
2. Run the cask release helper with the new version.
3. Let the helper validate the app bundle shape, zip the app, create/update the GitHub release artifact, compute
   SHA256, update the cask, commit/push the tap, and sync the local Homebrew tap.

MindWeaver preview releases are not Developer ID signed or notarized. Users may
need to bypass Gatekeeper after installing:

```bash
xattr -dr com.apple.quarantine /Applications/MindWeaver.app
```

This tradeoff avoids requiring Apple Developer Program membership for now.

Use the exported app bundle directly:

```bash
scripts/release \
  --mind-weaver-app ~/Projects/mind-weaver-swift/Archive/latest/MindWeaver.app \
  --mind-weaver-version 0.1.1 \
  --upload-mind-weaver-app \
  --create-mind-weaver-release
```

If the input is a `.app` bundle, the helper creates the release ZIP:

```text
dist/MindWeaver-<version>.zip
```

using `ditto -c -k --keepParent`, computes its SHA256, and updates
`Casks/mind-weaver.rb`. If the input is already a ZIP, it computes the checksum
directly.

Before updating/uploading the cask artifact, the helper verifies that the ZIP or
input bundle contains `MindWeaver.app` and `Contents/MacOS/MindWeaver`. It does
not require Developer ID signing or Apple notarization.

To preview without mutating GitHub, the tap, or the cask:

```bash
scripts/release --dry-run \
  --mind-weaver-app ~/Projects/mind-weaver-swift/Archive/latest/MindWeaver.app \
  --mind-weaver-version 0.1.1 \
  --upload-mind-weaver-app \
  --create-mind-weaver-release
```

To update the cask locally without uploading/committing, useful for testing:

```bash
scripts/release \
  --mind-weaver-app ~/Projects/mind-weaver-swift/Archive/latest/MindWeaver.app \
  --mind-weaver-version 0.1.1 \
  --no-tap-commit
```

To use an already-created ZIP instead of an app bundle:

```bash
scripts/release \
  --mind-weaver-app dist/MindWeaver-0.1.1.zip \
  --mind-weaver-version 0.1.1 \
  --upload-mind-weaver-app \
  --create-mind-weaver-release
```

`--upload-mind-weaver-app` uploads to the GitHub release at:

```text
Noswad123/mind-weaver-swift v<version>
```

If that release does not exist yet, add `--create-mind-weaver-release` to create
it before uploading the ZIP. Without that flag, the helper fails with a concise
message instead of a Python traceback.

After release, verify installation/update from the tap:

```bash
brew update
brew upgrade --cask mind-weaver
# or, on a clean machine:
brew install --cask Noswad123/arcana/mind-weaver
```

### First-time or auth troubleshooting

The first cask release required extra setup because the cask, release artifact,
and GitHub release did not exist yet. Future releases should not need that extra
manual setup.

If `gh release create` fails with a missing `workflow` scope, refresh GitHub CLI
auth for the same GitHub account that owns or can write to
`Noswad123/mind-weaver-swift`:

```bash
gh auth status -h github.com
gh auth refresh -h github.com -s workflow
```

If `gh auth refresh` says it received credentials for a different account, log
out of the wrong account or re-login as the intended one:

```bash
gh auth logout -h github.com
gh auth login -h github.com -p https -s repo,workflow
```

The browser/device flow must complete as the same account shown by
`gh auth status`, otherwise GitHub CLI will refuse to refresh the token.

If the tap repo is dirty while iterating on release tooling, either commit/stash
the changes first or intentionally use:

```bash
scripts/release ... --allow-dirty
```

To release formulae and the app cask together, select both targets:

```bash
scripts/release -t mw -t mind-weaver --mind-weaver-app /path/to/MindWeaver.app
```

The script checks clean working trees, creates and pushes `vX.Y.Z` tags,
downloads the GitHub tag archives to compute formula `sha256` values, updates
`Formula/*.rb` and/or `Casks/*.rb`, commits the tap changes, pushes the tap, and
syncs Homebrew's local tap clone so `brew upgrade <tool>` sees the new version
immediately. Pass `--help` for safety and workflow options such as `--no-push`,
`--no-tap-commit`, `--no-brew-update`, and `--skip-tests`.
