# Arcana documentation

See the [README](../README.md) for installation, HEAD update policy, and source
selection. Use [operations](operations/index.md) for coordinated maintenance and
migration procedures.

Start with [guided updates and recovery](operations/guided-updates.md) for canonical
manifest preflight, approvals, retained-keg migration, journal resume and deployment
gates; use [tap rename](operations/tap-rename.md) for identity/redirect prerequisites.

## Current checkout

- [Guides](guides/index.md) — task-oriented usage, including read-only watch
  configuration validation, [project checks](guides/project-checks.md), and
  [changelog archives](guides/changelog-archives.md).
- [Architecture](architecture/index.md) — implemented configuration and
  [collection contracts](architecture/project-collection.md), including local
  last-run state, bounded source adapters and
  [archive contracts](architecture/changelog-archives.md). Checked-in sources remain disabled;
  installed CLI use requires explicit publication and refresh.

## Scope and remaining inputs

- [Plans](plans/index.md) — proposed changes, separate from installed behavior.
- [Project updates](plans/project-updates.md) — collection and local changelog
  stashing only; external users/agents own analysis and tickets. Offline archive
  and regression tests passed. Canonical tickets own verification and acceptance;
  checkout implementation does not establish installed/macOS/Homebrew runtime
  qualification or human acceptance. Scheduling is deferred, not configured.
