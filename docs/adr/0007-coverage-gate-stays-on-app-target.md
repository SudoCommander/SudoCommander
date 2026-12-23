# ADR 0007: The coverage gate stays on the whole app target

- **Status**: Accepted
- **Date**: 2026-08-08

## Context

The Swift_Professional_Template ties coverage gates to project phases
(phase 1 ≥ 50%, phase 5 "Release" ≥ 80%). SudoCommander sits at **38.2%**
and would formally fall short of phase 1 — even though it has been shipping
for months and meets the remaining template requirements (check chain,
ratchets, ADRs, security policy, CI) at release level.

The obvious explanation was: the template targets SwiftPM libraries, where
almost everything is unit-testable; a GUI app has a large, untestable UI
share that drags the average down. Hence the proposal to scope the gate to
the **logic layer** only.

## Measurement

The proposal was measured before implementing it (per-file report from
`xccov`, classified by UI-ish file names):

| Layer | covered / total | Coverage |
|---|---|---|
| UI-adjacent (13 files) | 3927 / 9846 | **39.9%** |
| Logic/services (25 files) | 4191 / 11433 | **36.7%** |
| Total | 8118 / 21279 | 38.2% |

The assumption is therefore **refuted**: the UI layer is better covered than
the logic layer. SwiftUI view bodies are run through when they are
instantiated in ViewModel tests, while hard-to-test logic (process calls,
networking, modal dialogs) is barely covered.

## Decision

The coverage gate stays on the **whole app target**. A separate logic gate
is **not** introduced.

Instead the gate is raised from 35% to **37%** — the assured actual value
(observed runs: 37.5 – 38.2%) with some headroom against measurement
variance between test runs.

## Rationale

- A logic gate would check 36.7% instead of 38.2% — it does not make the
  number more meaningful, only smaller.
- It would require a maintained file classification. Every new file would
  have to be sorted in; a wrong classification would silently soften the
  gate. Cost without benefit.
- The template's phase gates (50/70/75/80%) remain valid as a **long-term
  target**, but are not a usable jump for an existing project. The
  ratchet — raise it to the actual value regularly — leads to the same goal
  without producing a permanently red gate that gets ignored out of habit.

## Where the leverage actually is

The measurement shows the real gaps (untested lines):

| Lines | Coverage | File |
|---|---|---|
| 3412 | 6.8% | `AppViewModel.swift` |
| 1424 | 15.0% | `ContentView.swift` |
| 1212 | 24.6% | `PanelViewModel.swift` |
| 786 | 0.0% | `SyncSheet.swift` |
| 457 | 9.5% | `RemoteFileService.swift` |

`AppViewModel.swift` alone holds **42%** of all untested lines. It is the
same file that ISSUES #1 wants to split up: the file split and the coverage
increase are the same task — extracted, focused types are testable, the
3000-line coordinator is not. See ISSUES #9.

## Consequences

- `scripts/coverage_check.sh` still checks exactly one number; the gate
  stands at 37% and may only rise.
- The per-file report is available via `just coverage-report --files`, to
  find the next lever instead of writing tests blindly.
- Once the project reaches 50% through the file split, the template's phase
  scale can serve as a yardstick again.
