# ADR 0010: Remove Smart Rename and the natural-language search

Date: 2026-08-14
Status: accepted

## Context

For the open-source release the two Apple-Intelligence features were
reassessed:

- **Smart Rename** (⌘⌥R): FoundationModels-based rename suggestions.
- **Natural-language search** (⌘⇧F, "Aa/AI" toggle): a FoundationModels
  prompt turned a German/English phrase into a structured
  `NaturalSearchFilter`.

Both worked only on macOS 26+ with Apple Intelligence enabled, produced
mixed-quality results in practice (the user's own verdict after extended
testing: "did not work well"), and carried disproportionate
maintenance surface: prompt texts, availability probing, error mapping,
a second search mode with its own state machine (submit/generation/
cancellation), and UI branches in every search-related view. A feature
that is unavailable on most machines and unconvincing where available is
a poor first impression for an open-source project.

## Decision

Remove both features entirely rather than hiding them behind a flag:

- Deleted: `SmartRenamer.swift`, `SmartRenameSheet.swift`,
  `AppViewModel+SmartRename.swift`, `NaturalLanguageSearch.swift`,
  `SmartRenameHeaderTests.swift`, plus all menu items, shortcuts
  (⌘⌥R, ⌘⇧F), context-menu entries, onboarding steps, and the
  NL search mode (`PanelSearchMode`, submit/clear/toggle plumbing).
- **Kept:** the deterministic filter engine. `NaturalSearchFilter` and
  `NaturalLanguageSearch.apply(_:to:)` moved into
  `SearchQueryParser.swift` — they power the plain search's power
  syntax (`*.pdf`, `ext:pdf,docx`, `>5MB`, `>2025-01-01`,
  `kind:folder`, quoted phrases), which is parser-based and works on
  every supported macOS. `SearchQueryParser` + its tests stay.

The cross-engine review of the removal plan (Codex + Grok agent) flagged
exactly this trap: an over-eager cut would have deleted the power syntax
along with the AI mode. The engine split (LLM front-end vs deterministic
filter core) made the partial keep clean.

## Consequences

- No FoundationModels/Apple-Intelligence dependency anywhere in the
  code; the SDK-conditional catalog keys and availability probes are
  gone, and with them ~43 catalog entries.
- The search field always behaves the same on every machine — one mode,
  live substring + power syntax.
- Core files shrink (PanelViewModel 1539 → 1266, FilePanelView
  1154 → 1024 lines); ratchets lowered to 1500/920 (ISSUES.md #1).
- Reintroducing an AI-assisted feature later would be a new decision
  (new ADR), ideally as an optional extension rather than a second mode
  woven through the search state machine.
