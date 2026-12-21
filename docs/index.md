# Arcana documentation

See the [README](../README.md) for installation, HEAD update policy, and source
selection. Use [operations](operations/index.md) for coordinated maintenance and
migration procedures.

Start with [guided updates and recovery](operations/guided-updates.md) for canonical
manifest preflight, approvals, retained-keg migration, journal resume and deployment
gates; use [tap rename](operations/tap-rename.md) for identity/redirect prerequisites.

## Current checkout

- [Guides](guides/index.md) — task-oriented usage, including read-only watch
  configuration validation and [project checks](guides/project-checks.md).
- [Architecture](architecture/index.md) — implemented configuration and
  [collection contracts](architecture/project-collection.md), including local
  last-run state and bounded source adapters. Checked-in sources remain disabled;
  installed CLI use requires explicit publication and refresh.

## Planned extensions

- [Plans](plans/index.md) — proposed changes, separate from installed behavior.
- [Project updates](plans/project-updates.md) — incremental upstream/peer checks
  and last-run tracking are implemented in the checkout; review/opportunities and
  agent-ready evidence packets remain planned. ARC-0066 offline regressions passed;
  bounded acceptance is recorded in the canonical ticket, separately from
  installed/macOS/Homebrew runtime qualification.
