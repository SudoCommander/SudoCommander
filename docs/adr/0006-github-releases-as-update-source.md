# ADR 0006: GitHub Releases as the sole update source

- **Status**: Accepted (replaces the self-hosted manifest)
- **Date**: 2026-07-04

## Context

The in-app update check queried a self-hosted JSON manifest on our own server
(`latest.json` behind a reverse proxy). The manifest had to be uploaded by
script after every release — a second, manual step that could be forgotten and
that decoupled the version information from the file actually published.

On top of that, it anchored server infrastructure (domain, paths, proxy
configuration) in the source code and in the documentation — an obstacle to the
planned publication of the repository.

## Decision

The update check uses the **GitHub Releases API**
(`/repos/SudoCommander/SudoCommander/releases/latest`). The GitHub release is
the single source of truth; the manifest and the deploy script are dropped.

## Rationale

- A single step: create a release with the DMG attached — done. No way left for
  manifest and artefact to drift apart.
- `releases/latest` automatically hides drafts and pre-releases.
- No infrastructure of our own, no server details in the repository.

## Consequences

- As long as the repository is private, the API returns `404` for users who are
  not signed in; the check then silently does nothing and activates itself
  automatically as soon as the releases are public.
- There is no longer any way to announce an update without publishing a release
  — deliberately so.
- The client must tolerate GitHub API rate limits (one call per app launch,
  errors are swallowed silently).
