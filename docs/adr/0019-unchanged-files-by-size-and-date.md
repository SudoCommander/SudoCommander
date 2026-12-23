# ADR 0019: Unchanged files are recognised by size and modification date

- **Status**: Accepted
- **Date**: 2026-10-27
- **Supersedes**: ADR 0003 in part — the rule "files of the same name are
  replaced". ADR 0003 itself stays unchanged (METHODOLOGY §11).

## Context

SudoCommander is meant to work as a delta backup tool: a local folder copied
onto an external APFS drive again and again, where a run transfers only what
changed. Two rules prevented that:

- **Folder merge** (F5 onto an existing folder, ADR 0003): every file of the
  same name was replaced, unchanged ones included. Each run was a full copy,
  and every old version went to the Trash of the destination volume — the
  Trash grew by the size of the backup per run.
- **Sync quick mode** compared kind and size only; the modification date was
  ignored on purpose. A file changed at the same size counted as identical
  and was not copied.

The date was ignored because "even `cp` produces a new mtime" (v0.6.44, the
panel comparison). That does not hold for copies SudoCommander makes itself:
the copy engine uses `copyfile` with `COPYFILE_METADATA` (dates included),
the sync executor `FileManager.copyItem`. Both keep the modification date, so
after one of our copies both sides carry the same date.

## Decision

A destination file counts as an **unchanged copy** of the source when both
are regular files, their sizes are equal, both dates are known and the dates
lie at most **two seconds** apart. One pure function, `UnchangedFileCheck`,
holds the rule for the merge and the sync quick mode.

- **Merge** (`mergeCopy`): an unchanged file is skipped — before the
  newer-file question, with no temp copy, no swap and nothing in the Trash.
  Its bytes count as processed for the progress bar; the completion message
  names the number of skipped files ("Copied: 1 items · 42 unchanged files
  skipped"). This covers every route into `mergeCopy`: F5, paste, drag & drop
  and the local import of an SFTP download (the network transfer itself still
  fetches every selected file).
- The skip also requires that the destination already carries the source's
  spelling. On a case-insensitive volume "README.md" finds "readme.md"; the
  replacement adopts the source spelling, as before. Unicode forms (NFC/NFD)
  count as the same name: HFS+ always stores decomposed names, and comparing
  forms would re-copy every such file on every run. A case-sensitive source
  can hold two names that differ only in case; neither is skipped once the
  other was handled in the same folder, and the last one written wins, as
  before.
- The merge text of the conflict dialog mentions the skip only for routes
  that skip (`mergeSkipsUnchanged`); moves and remote uploads keep the old
  text.
- **Sync quick mode**: a same-size pair that is not unchanged becomes an
  entry "Modified date differs" plus the newer-side note — a preselected
  `replace` one way, a deselected `conflict` both ways.

## Rationale

- Size plus modification date is rsync's default quick check. It needs no
  read of the file content, so a repeated run over a large tree costs one
  `stat` per file.
- **Tolerance**: FAT and exFAT store modification times in two-second steps.
  `FileOperationService.isNewer` already used "more than two seconds"; it now
  reads the same constant, so the difference falls into exactly one of three
  ranges: |Δt| ≤ 2 s unchanged, destination more than 2 s newer → the
  existing newer-file question, source more than 2 s newer → replace.
- **A missing date** never counts as unchanged: copying is the safe direction.
- **Regular files only**: `entryKind(at:)` classifies symlinks as files, and
  a link's size is the length of its target path. Link pairs keep the old
  behaviour (replace).
- Alternative "hash every same-size pair": exact, but it reads both files in
  full on every run — exactly what a delta backup should avoid. It remains
  available as the sync's SHA-256 mode.

## Consequences

- **Known limit**: a content change that keeps both the size and the
  modification date is not detected — for example by tools that reset the
  date, or by two writes of the same size within two seconds where the
  backup caught the first. rsync without `--checksum` has the same limit.
  The exact path is the sync with SHA-256.
- FAT32 stores local time without a zone: after a daylight-saving change all
  dates on such a volume can appear shifted by an hour, and every file then
  counts as changed (one extra full copy, no data loss). APFS and HFS+ store
  UTC and are not affected.
- **Deep mode** is unchanged: for same-size pairs the hash alone decides,
  equal bytes are identical whatever the dates say. A later quick run then
  lists such a pair as "Modified date differs" — the dates still differ.
- The **panel comparison** (⌘\) keeps ignoring the date (v0.6.44,
  `test_Quick_SameSize_DifferentMtime_StillIdentical_v0_6_44`). It marks and
  selects; it does not copy. Changing it would bring back many markers for
  folders copied by tools that set a new date (`cp` without `-p`,
  `git checkout`, downloads).
- **Out of scope**, behaviour unchanged:
  - `mergeMove`: a move must drain the source; skipping would leave files
    behind.
  - Top-level file → file overwrite in `runCopyLoop`: the user decides
    explicitly in the conflict dialog.
  - SFTP and other remote merges: own transaction logic, own newer check.
- Tests that wrote two same-size files within milliseconds and expected a
  replacement now set an older destination date; written that way the files
  are "unchanged" by definition.
