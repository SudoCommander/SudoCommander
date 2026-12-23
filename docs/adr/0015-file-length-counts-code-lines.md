# ADR 0015: The file-length ratchet counts code lines, not comments

- **Status**: Accepted
- **Date**: 2026-09-24

## Context

SwiftLint's `file_length` rule counted every line, including comments. The
`file_length` error threshold is a ratchet (ISSUES.md #1): it may only be
lowered, and files that grow past it must be split. Adding DocC documentation
comments (summary, `- Parameters:`, `- Returns:`, `- Throws:`) to the non-UI
code for the open-source release pushed `PanelViewModel.swift` from 1460 to
1582 lines — past the 1500 error threshold — and `RemoteFileService.swift` past
the 800 warning threshold, without a single changed line of code. The ratchet
thus penalised exactly the documentation the project wants.

## Decision

`file_length` ignores comment-only lines (`ignore_comment_only_lines: true`;
SwiftLint then also skips blank lines), and the error threshold is lowered at
the same time from 1500 to 1070 lines of code; the warning threshold stays at
800.

## Rationale

The ratchet exists to keep files structurally small — that is a property of
code, not of its documentation. Measured as code lines, the largest file today
(`ContentView.swift`) has 1062 lines, so 1070 keeps the ratchet at the current
state, as before (1500 at 1494 lines). For typical files (20–30 % comment and
blank lines) 1070 code lines correspond to roughly 1350–1500 total lines, i.e.
equal to or stricter than the old threshold. Alternatives:

- Keep counting all lines and split files whenever documentation grows —
  rejected: forces structural churn for prose, and discourages documentation.
- Remove documentation from the largest files — rejected: the opposite of the
  open-source goal.
- Raise the threshold — rejected: the ratchet may never be raised.

`PanelViewModel.swift` was additionally split (standalone types moved to
`FilePanelTab.swift`, `SelectionSizeSummary.swift`, `ShellScriptLauncher.swift`),
because the file was large regardless of the counting method.

## Consequences

- Documentation comments no longer affect the file-length gate.
- The 800-line warning now also means 800 code lines; a file with many comment
  lines may exceed 800 total lines without a warning.
- The threshold 1070 may only be lowered further (target 1000, ISSUES.md #1).
- `type_body_length` is unchanged (SwiftLint already excludes comments there).
