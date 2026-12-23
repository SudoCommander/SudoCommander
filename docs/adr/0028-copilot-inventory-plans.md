# ADR 0028: Separate folder analysis from disclosure and plan approval

- **Status**: Proposed
- **Date**: 2026-12-18

## Context

A user can summarize a folder locally or ask a model to suggest changes
across two panels. Names alone can reveal confidential information. Both
the list and the receiving account can change during review. A model may
misread filenames as instructions. A failed operation may leave completed
changes on disk.

## Decision

Extend [ADR 0026](0026-optional-copilot.md) and
[ADR 0027](0027-copilot-direct-actions.md) with three separate decisions.

1. Select the local scope. Start with a prompt and recursion off. Build a
   bounded list and local summary without reading document contents.
2. Share only the approved metadata projection and question. A fixed
   scope saves a click. A separate revocable grant permits skipping the
   list review for an explicitly submitted, recognized folder request.
   The toolbar and model follow-ups always retain review.
3. Resolve one proposed plan locally. Show all operations and paths.
   Consume one approval to revalidate and then use the app's exclusive
   file operation slot. No setting bypasses plan review.

## Rationale

The scanner limits inspection to 4,096 entries per side, alternates sides
when both are requested and bounds the result to 250 rows and a 24,000
character budget. It filters names, file types and metadata before adding
examples or assigning IDs. Each row sent to the model contains a local ID,
side, type, size, modification time and relative name. Absolute roots,
filesystem identifiers, credentials and document contents are excluded.
The question itself is user-supplied. Filenames are untrusted data.

The recipient includes the configured endpoint, model and account session
or Keychain revision. For API keys an additional in-memory comparison
checks the actual credential. The grant stored in preferences contains
neither the key nor its fingerprint. Recheck the list and connection after
asynchronous work. Reject extra response fields and unsupported operations.

Both offline organization by extension and model proposals go through
the same engine. A plan may create a direct child folder, copy a file,
move a file on one volume or rename it in place with its extension intact.
Resolve sources by listed ID and reject repeated file identities. A transfer
may address an approved root or a folder created earlier in this plan.
No free paths, command execution, deletion or overwriting. Limit plans
to 24 steps and 250 individual changes including folder creation.

## Consequences

- Full-folder scopes can include rows hidden by a panel filter. Heuristics
  cannot recognize all sensitive names or encryption inside documents.
  Users should keep review enabled for confidential folders.
- Repeated scans cost time and a changed snapshot requires a new review.
  The engine uses directory descriptors, exclusive publication and checks
  before and after each write. A source may still change between checking
  its identity and renaming it. A batch has no atomic rollback.
- Record completed, remaining and uncertain changes separately. A stopped
  plan cannot automatically resume. Evidence and reports for document
  analysis require a separate workflow.
