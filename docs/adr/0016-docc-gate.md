# ADR 0016: DocC documentation build as a pre-push and CI gate

- **Status**: Accepted
- **Date**: 2026-09-24

## Context

The non-UI code carries DocC-style documentation comments (summary,
`- Parameters:`, `- Returns:`, `- Throws:`, ``Symbol`` links) for the
open-source release. Such comments rot silently: renaming a parameter or a
type leaves a doc comment that names something that no longer exists, and
nothing in the existing check chain notices. `xcodebuild docbuild` does
notice — it reports unresolved symbol links, documented parameters that do not
exist (e.g. an external label documented instead of the parameter name) and
malformed markup — but only as warnings in a build nobody runs.

## Decision

`scripts/docc_check.sh` builds the app target's documentation with
`OTHER_DOCC_FLAGS=--warnings-as-errors`; it runs in `just prepush`
(`just docc-check`) and as a step of the CI job "Build & Test".

## Rationale

The gate checks the formal consistency between comments and code, which no
other tool covers, at low cost (about 15 s incremental locally, one extra
build step in CI). Letting DocC fail by itself (`--warnings-as-errors`) avoids
parsing build logs, and compiler warnings of the same build do not interfere.
It runs in `prepush`, not in `check`, to keep the everyday check fast.

Not chosen:
- Documentation coverage as a gate — DocC only offers an experimental
  coverage report; a coverage number would push trivial comments.
- Style rules (one-sentence summary, mandatory `- Throws:`) — not checkable by
  DocC; they remain a review convention.
- Publishing the DocC archive as a website — no external API consumers yet.

## Consequences

- A rename that leaves a stale doc comment fails `just prepush` and CI.
- Whether a comment is *true* (e.g. which errors a function really throws) is
  still not checked by any tool.
- The gate relies on DocC's `--warnings-as-errors` flag being supported by the
  Xcode version in CI.
