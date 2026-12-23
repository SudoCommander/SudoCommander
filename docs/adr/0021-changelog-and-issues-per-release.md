# ADR 0021: Public changelog and known issues only per published release

- **Status**: Accepted
- **Date**: 2026-11-08

## Context

Before 0.9.0, `CHANGELOG.md` and `ISSUES.md` served development: the changelog
recorded every change in detail from 0.7.056 on, and `ISSUES.md` was a
numbered list of open debt with internal findings. Code comments and earlier
ADRs cite its entries as "ISSUES #N". With 0.9.0 the repository is published
for users, who need neither the development detail nor the debt list.

## Decision

`CHANGELOG.md` gets one user-facing entry per published version, and
`ISSUES.md` lists the known issues of the current release; both change only
when a version is published.

## Rationale

A user asks what a release changes and what does not work yet. A changelog
with a few hundred internal entries per version and a debt list sorted by
internal numbers answer neither question. The detailed record keeps its value
for development, so it continues outside the public repository instead of
being deleted.

## Consequences

- The detailed development log and the numbered debt list are kept outside
  the public repository. Code comments no longer name debt numbers.
- Earlier ADRs cite records kept outside the repository: the numbered debt
  list ("ISSUES #1"; ADRs 0002, 0007, 0008, 0010, 0015, 0018), the former
  detailed changelog ("CHANGELOG 0.8.4"; ADR 0020), an internal test report
  (ADR 0018) and a review report (ADR 0012). As accepted ADRs they stay
  unchanged.
- Writing the release entry takes a deliberate summary step: the user-facing
  wording is written when the version is published, not collected during
  development.
