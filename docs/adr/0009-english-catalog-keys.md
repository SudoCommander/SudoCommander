# ADR 0009: English string-catalog keys (sourceLanguage en)

Date: 2026-08-09
Status: accepted

## Context

Since the app became bilingual (v0.7.06x), the German string literals in the
code WERE the catalog keys (`sourceLanguage: de`, English as translation).
That was the lowest-risk path at the time: 577 existing German call sites
could be localised without a single risky rewrite, and a missing catalog
entry still degraded to a readable German sentence.

For an open-source repository the convention is inverted: contributors expect
English source literals. The user decided to migrate.

The failure mode of ANY key change is silent — a key that no longer matches
its catalog entry compiles, runs, and simply renders the raw key. The
migration was therefore designed around compiler-verifiable invariants, and
the concept was cross-engine reviewed (Codex + Antigravity) before execution;
the review found, among others, that a staged rollout is impossible (English
users would see German until the last stage) and that `developmentRegion`
had to flip alongside the catalog.

## Decision

One atomic migration commit, driven by the **compiler's own extraction**
(`SWIFT_EMIT_LOC_STRINGS` → `.stringsdata` with file/line/byte-column per
key) rather than text search:

- `Localizable.xcstrings`: `sourceLanguage: "en"`; keys are the English
  texts (the former `en` translations); German is the single translation.
  Runtime-built keys (help-sheet tables, dynamic `LocalizedStringKey(var)`)
  are marked `extractionState: "manual"`.
- ~790 call sites rewritten (app + tests) by byte offset, descending, with
  interpolations transplanted in order (placeholder order DE↔EN was proven
  identical for all keys beforehand).
- `developmentRegion` de → en (otherwise the bundle would keep falling back
  to German).
- Chain-rename protection: `Archiv`→`Archive` and `Archive`→`Archives`
  overlap; already-migrated literals are never re-mapped. The ONE ambiguous
  site this rule cannot decide (a test asserting the plural key) was fixed
  by hand.

Deliberately NOT replaced (data, not UI): path components
(`appendingPathComponent("Downloads")` etc.), LLM prompt fragments
(`SmartRenamer`), plain string-builder appends, and the archive `verb:`
test hook. The former German string SENTINEL (`verb == "Verschiebe"`
deciding copy-vs-move) was eliminated in a prep commit (`isMove: Bool`).

## Invariants (all enforced, now permanently via `just prepush`)

1. No German-looking key in the compiler extraction.
2. Every extracted key exists in the catalog (this rule would have caught
   the four pre-existing silent bugs: the content-check marker, the
   "… and %lld more errors" line, the AI-filter prefix and `Query: ` — none
   of these ever resolved, English users saw German).
3. Every catalog key is either extracted or declared `manual`.
4. German rendering changes ONLY at the documented spots: 8 collision merges
   (two German wordings → one, e.g. the two German variants of "Paste" per
   macOS convention), the dissolved nested sentence
   (verb + objects composed from fragments → one key per full sentence — composing
   localised fragments breaks word order in other languages), and the
   `Edit`-key latent bug (German users saw "Edit").

Permanent guards: `scripts/catalog_check.py` (gate in `just prepush`) and
`LocalizationCatalogTests` (samples German resolution incl. the
whitespace-sensitive keys, plus a negative probe proving the probe works).

## Consequences

- New user-facing strings are written in ENGLISH in code; the German
  translation is added to `Localizable.xcstrings` in the same change. The
  catalog gate fails the push if either half is forgotten.
- ~18 stale catalog entries (reworded long ago, no call site) were dropped;
  ~20 previously untranslated strings got proper entries.
- `git blame` on localised lines points at the migration commit.
- The old German-keyed catalog remains fully recoverable from git history.
