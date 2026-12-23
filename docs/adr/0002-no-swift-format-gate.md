# ADR 0002: swift-format is not adopted as a mandatory gate

- **Status**: Accepted
- **Date**: 2026-08-05

## Context

The Swift_Professional_Template mandates `swift-format` as a gate
(`just format-check` in `check` and `prepush`, plus a pre-commit hook).
SudoCommander adopts the template retroactively, with ~19,300 lines of
production code and ~4,700 lines of tests already in place.

Measurement against the existing code (template configuration):

| Category | Findings |
|---|---|
| Layout (Indentation, AddLines, Spacing, LineLength) | ~2,170 |
| Semantic rules (OrderedImports, TrailingComma, …) | ~77 |
| **Total** | **~2,250** |

The layout rules of `swift-format` **cannot** be switched off via the
`rules` section — they are part of the formatter, not of the optional
checks. A gate is therefore only available at the price of reformatting the
entire code base.

## Decision

`swift-format` is **not** added to `just check` / `just prepush` and **not**
to the pre-commit hook. A `.swift-format` configuration ships with the
project and can be used manually via `just format` or `just format-check`.
SwiftLint remains the binding style gate.

## Rationale

- Reformatting ~2,400 places produces a diff that overwrites the
  `git blame` history of practically every line — the traceability of
  changes is worth more in a grown project than uniform line wrapping.
- The existing code is **not** unformatted, but consistent in its own,
  SwiftLint-compliant style. The gain would be cosmetic.
- The genuinely quality-relevant share (~77 semantic findings) is small and
  largely cosmetic as well (import ordering, trailing commas).
- SwiftLint already covers the relevant style and complexity rules and is
  anchored in the project with ratchets.

## Consequences

- The formatting style stays "as grown"; SwiftLint secures consistency.
- Anyone wanting to create a new file in swift-format style can apply
  `just format` to that file specifically — that violates no gate.
- Should the existing code be touched on a large scale anyway in the future
  (for instance during the file split from ISSUES #1), the formatting can be
  brought along file by file and the gate then enabled step by step. This
  ADR would then have to be replaced.

## Middle ground considered

`format-check` could be limited to **changed** files
(`git diff --name-only`) instead of running over the whole code base. That
would bring the semantic rules to new code without touching old places.

Not implemented, because it introduces a third style authority next to
SwiftLint and the grown style: a file touched for some other reason would
then have to be reformatted completely — the diff of a one-line change would
cover half the file. Remains an option when ISSUES #8 is tackled.
