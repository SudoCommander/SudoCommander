# ADR 0029: Bind document reports to reviewed excerpts

- **Status**: Proposed
- **Date**: 2026-12-18

## Context

A folder list cannot establish the audience or learning objectives of a
course. Reading the underlying material can expose sensitive text, hidden
values and presenter notes. A user must be able to inspect and reduce the
disclosure, verify citations and keep a report without granting a model
permission to change files. The original document may change after review.

## Decision

Extend [ADR 0028](0028-copilot-inventory-plans.md) with a document mode
in the existing analysis sheet. Keep separate decisions for local reading,
one transmission, saving a report and approving a file plan.

1. Enumerate local names and metadata first. Allow explicit reading of up
   to 16 selected regular files of at most 32 MiB each. Validate the file
   descriptor and inventory before use. Check identities and stamps again
   after reading. Keep a bounded snapshot in memory. Resolve no document
   links on the network and launch no Office application.
2. Use PDFKit, optional local Vision recognition for image pages, bounded
   Office XML parts and plain text line ranges. Reject encrypted or macro
   formats. Skip recognized hidden elements and flag omissions. Cap each
   document at 180 excerpts and 90,000 UTF-16 units. Inspect at most 200 PDF
   pages with up to 30 OCR attempts. Limit XML to 12 MiB per part and
   40 MiB overall. Reject DTDs and disable external entity resolution.
3. Display names, locations, text and destination. Accept deletion only.
   Keep the source files untouched. An explicit selection tool takes turns
   across files within the 120-excerpt and 60,000-unit request limits,
   counting names and locations. It never includes unchecked excerpts.
4. Require a fresh opt-in and send action even in direct mode and with a
   saved folder permission. Capture the precise question, selected text,
   destination and language. Consume approval on submission and invalidate
   it on edits. Recheck the inventory, recipient and selection after
   asynchronous checks. Send only the question and approved passage IDs,
   filenames, locations and text as user data. Require a strict report
   schema and `store=false` on every connection. Do not retry with a
   different model, relaxed schema or broader input.
5. Reject missing, repeated within a finding, or unknown references.
   Require at least one citation per submitted document for the initial
   report. Follow-ups may cover a subset. Show the exact submitted text
   on citation clicks. Start a follow-up with those same excerpts and a
   blank question. Send no prior conversation. Discard reports and text
   on sheet close. Keep question and cited summary in the temporary chat.
6. Export a selected result as a new DOCX, XLSX or Markdown file with
   references. Keep the excerpt text out of the rendering data. Write
   literal spreadsheet strings, escape markup and publish with exclusive
   rename. Further exports of the same report need no source access.
7. For unambiguous findings only, resolve file IDs locally and propose
   titles as single names. Preserve extensions when renaming. Group by
   topic on the respective side when sorting. Apply the full preview,
   validation, approval and partial completion rules of ADR 0028.

## Rationale

An untrusted filename, excerpt or reply can contain apparent instructions.
A report schema provides no action channel. Only the local inventory can
turn an approved reference into a file operation. Showing the frozen text
keeps citations inspectable after shortening and prevents a follow-up from
silently restoring removed content. A report remains useful after the
source listing changes.

## Consequences

- Reader coverage is deliberately limited. OCR can be wrong. Hidden and
  covered text may be present despite detection. Stored formula results
  can differ from what the spreadsheet displays. Review the exact text
  before sending and compare important claims with the originals.
- Reference validation establishes an ID mapping. It cannot certify
  meaning, completeness or accuracy. A service may retain data despite
  the storage flag. Providers without schema support can reject requests.
- A changed panel or source can prevent further requests and plans.
  Saving outside both panel folders keeps their listings intact.
  Completed file changes have no automatic rollback.
- The [Mac test guide](../copilot.md) covers manual verification.
  Independent architecture and security review and practical acceptance
  on macOS 14 remain outstanding.
