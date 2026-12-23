# Contributing to SudoCommander

Thanks for taking a look. This is a native macOS app built with SwiftUI and
AppKit — one app target plus an XCTest target, **no external dependencies**,
deliberately not sandboxed.

## How this repository is updated

This repository receives reviewed snapshots. Development
happens in a separate repository, and each snapshot is exported from it. A
pull request is therefore not merged with the merge button: an accepted change
is applied in the development repository and arrives here with the next
release commit, whose message names the contributor. Issues and pull requests
are welcome all the same — a pull request is the clearest way to propose a
change.

## Setup

```bash
git clone https://github.com/SudoCommander/SudoCommander.git
cd SudoCommander
just bootstrap      # verifies tooling, installs pre-commit hooks
```

Required: Xcode 16 or newer (the full app, not just Command Line Tools; CI
uses the default Xcode of GitHub's macOS 15 runner, 16.4 in November 2026),
plus `just`, `swiftlint`, `gitleaks` and `pre-commit` (all via Homebrew).

## The check chain — this is the important part

```bash
just check      # SwiftLint, tests and release-script tests — after EVERY change, before every commit
just prepush    # additionally tests with coverage, coverage gate, string-catalog check,
                # DocC gate and gitleaks — before every push
```

A change is not done until `just check` is green. Run `just prepush` **before**
pushing and wait for its result — CI must never go red by surprise.

## Ratchets — thresholds may only improve

| Ratchet | Value | Rule |
|---|---|---|
| Line coverage | ≥ 50 % | may be raised, never lowered |
| SwiftLint `file_length`, error threshold | 1070 code lines | may only be lowered (target 1000); comment-only lines don't count (ADR 0015) |
| SwiftLint `type_body_length`, error threshold | 896 lines | may only be lowered (target 800) |

If a file grows past its threshold, split the file — don't raise the threshold.

## Expectations for a pull request

- **Every bug fix gets a regression test** that would have caught the bug.
  Every feature gets at least one test.
- **Test naming**: `test_<unit>_<condition>_<expectation>()`.
- Tests must be **language-agnostic**: assert against `String(localized:)`
  rather than hardcoding German output — the UI ships in English and German.
- **User-facing strings** go through the String Catalog
  (`Localizable.xcstrings`); the ENGLISH literal is the key
  (`sourceLanguage: en`, ADR 0009) and the German translation is added to
  the catalog in the same change — `just prepush` enforces both. Note that
  `Text(someVariable)` uses the *verbatim* initializer and is NOT localized —
  use `Text(LocalizedStringKey(…))` there.
- **Describe user-visible changes** in the pull request. `CHANGELOG.md` and
  `ISSUES.md` are updated when a version is published (ADR 0021).
- Decisions with lasting consequences get an ADR in `docs/adr/`
  (template: `0000-template.md`).

`swift-format` is intentionally **not** a gate — see
[ADR 0002](docs/adr/0002-no-swift-format-gate.md). SwiftLint is the binding
style gate.

## Ground rules for file operations

This is a file manager; bugs here cost people their data. Non-negotiable:

1. **Copy/move never deletes an existing folder** — overwriting a folder merges
   ([ADR 0003](docs/adr/0003-merge-instead-of-replace.md)). A file never replaces a
   folder.
2. **Write first, replace second**: copies go through a temp sibling and an
   atomic rename; the old target is removed only after a successful write.
3. **Trash before delete**, wherever the volume has one.

The directory *synchronizer* is the deliberate exception — it may replace a
folder and move destination-only entries to the Trash, but such entries start
deselected in the dialog, and "All" never selects a folder replacement.

## Reference documents

| Document | Contents |
|---|---|
| `METHODOLOGY.md` | Full development guidelines |
| `ARCHITECTURE.md` | Architecture, components, invariants |
| `SECURITY.md` | Security policy and properties |
| `ISSUES.md` | Known issues of the current release |
| `CHANGELOG.md` | User-facing changes of each release |
| `docs/adr/` | Architecture Decision Records |

## Feedback in English or German

Check [known limitations](ISSUES.md) and existing issues before starting
a new thread. Choose [Report a bug](https://github.com/SudoCommander/SudoCommander/issues/new?template=bug.yml),
[Suggest an improvement](https://github.com/SudoCommander/SudoCommander/issues/new?template=feature.yml)
or [Ask a question](https://github.com/SudoCommander/SudoCommander/issues/new?template=question.yml).
Use test data. Redact personal details and both panes in screenshots.

## Reporting security issues

Please do **not** open a public issue — see [SECURITY.md](SECURITY.md).
