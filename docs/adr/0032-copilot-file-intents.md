# ADR 0032: Resolve conversational file references locally

- **Status**: Proposed
- **Date**: 2026-12-25

## Context

A request to copy a file and give the copy a new name fits one F5
operation. It used to open a folder review. Folder plans accept only
indexed sources and cannot name an individual copy. The sidebar also
lost the connection between a new file and a follow-up about that file.

## Decision

Amend [ADR 0031](0031-copilot-single-file-actions.md) and
[ADR 0027](0027-copilot-direct-actions.md). Resolve a common file request
from local language input or a structured model proposal on the Mac,
then bind approval to the preview and the verified local items.

## Rationale

The model can express a role without seeing a path, a cursor filename or
an operation log. The app has the relevant panel state. It checks marks
before the cursor, validates an explicit count, resolves named sources
against visible files and verifies any previous output. A new basename
in a structured action must occur in the current request. A suggested
name from ordinary conversation still needs the distinct local rename
offer. The separate folder analysis protocol remains unchanged.

## Consequences

The menu exposes view, edit, rename and panel switching. The native
transfer engine accepts the source approval for exact destinations.
A named copy or single rename needs one explicit approval in either
mode. Moves retain their second confirmation outside Direct mode.
Ordinary copy conflicts discard the follow-up reference. A named copy
stops on conflict. A previous result must still match its side, tab,
location, name and file stamp. Only one result is remembered in memory.
Opening an external editor remains an explicit F4 operation.
