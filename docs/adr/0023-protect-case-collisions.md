# ADR 0023: Keep every source when sibling names collide

- **Status**: Accepted
- **Date**: 2026-11-24
- **Amends**: [ADR 0019](0019-unchanged-files-by-size-and-date.md), the last-writer rule for case variants.

## Context

A case-sensitive directory can hold two different files called `README` and
`readme`. On an ordinary APFS destination those names address one entry.
During a move-merge the first source can have been removed before the second
replaces its contents. A folder-level overwrite decision does not choose one
of these two source files. Conversely, where both sides distinguish the names,
two exact pairs can be compared and transferred independently.

## Decision

For local copy and move merges, check the sibling names before writing any
member of a potentially colliding group. On a case-insensitive destination,
or when its naming rules are unknown, leave the entire group untouched and
report its members. Other independent entries may proceed. A staged subtree
with such a conflict is not published. The ordinary unchanged-file and
newer-destination rules still apply to unambiguous entries.
For a top-level selection that keeps the original names, check distinct
spellings before the first conflict prompt. An “overwrite all” choice does
not implicitly pick between selected case variants. When distinct source
paths share an exact basename (for example in search results), an overwrite
resolver similarly cannot choose which selected contents survive. Leave
both sources and any old destination untouched and report the source paths.
The no-resolver mode generates a free name for each top-level conflict,
including case variants and exact duplicates, so it can still copy or move
both. This exception is not a folder-level overwrite or merge.

In a directory synchronization, match exact spellings on two case-sensitive
sides. Leave ambiguous groups out of all actions, including deletion. Only
fold different spellings into one matched pair when both directories are
known to be case-insensitive. A lone unmatched spelling on each side (e.g.
`Foo` only on the left and `foo` only on the right) is not inferred to
be a rename: the executor addresses both sides by one relative path and
cannot safely choose that intent. This also applies if a volume's rule is
unknown. For a whole new or replacement tree, check the names all the way
down against the receiving volume in the preview and again at execution.
The staging tree must contain the same entry names and kinds before publication.

The read-only panel comparison also controls the automatic F5/F6 selection.
It matches exact stored names first and folds an unmatched one-to-one pair
only between two known case-insensitive folders. On mixed or unknown volumes
a competing spelling, including its exact siblings, is shown as unverified
and is not automatically selected. If the other panel is empty its directory
still supplies the volume rule. A genuinely unreadable pair has the same
non-actionable marker; independent verified differences remain selectable.

## Consequences

Listing order never chooses which contents survive. Ambiguous names can
require manual renaming, including on a volume with unknown capabilities.
Unicode case folding is independent of the user's locale. The integration
tests cover ordinary and case-sensitive APFS. They do not establish that
Foundation's fold models every naming rule of another filesystem or server.
This decision changes no remote publication or ordinary overwrite policy.
