# ADR 0026: Optional Copilot with local action approval

- **Status**: Proposed
- **Date**: 2026-12-18

## Context

People want to express tasks across the two file panels in German or English.
For example, “Copy all PNG files” must respect the current filter and work
without signing in. The file manager runs with the user's file access, so
model output must never grant authority over the filesystem. The ordinary
search and rename flows from [ADR 0010](0010-remove-ai-features.md) must
remain available on every supported Mac.

## Decision

Keep Copilot in an optional, initially offline view and require the file
manager to resolve, preview, confirm and revalidate each proposed action
against the two open local panels.

## Rationale

The local parser handles common commands. A separately submitted question
may produce an answer or one suggestion from a finite catalog. A proposal
can include a simple filename mask for selection. It cannot supply a path,
a command line or executable code. A proposal is never a file operation.
The same preview and regular file services handle both sources. The app
can therefore enforce its usual conflict and sheet behavior locally.

Native APIs preserve the deployment target and the dependency policy in
[ADR 0004](0004-no-external-dependencies.md). A ChatGPT login uses the
system browser, a short-lived loopback listener and a verified authorization
code flow with PKCE. API keys are bound to a specific provider and base URL.
Secrets live in the local Keychain. An open directory can never configure a
service by providing a settings file.

## Consequences

- Ordinary model requests include the typed text, language, active side,
  number of marks and instructions describing the actions. To interpret
  follow-ups, they can carry up to three completed plain exchanges with
  the same model (at most 4 KiB per pair) in the same panel context.
  The input area discloses this before submission. Text-only advice,
  inventories and document requests use separate inputs without history.
  Local paths, listings and file contents stay out of chat unless the
  user includes them in a message.
- Opening Copilot with ChatGPT selected reads the stored account once.
  A denied or canceled read requires an explicit retry. The account read
  cannot initiate a sign-in, a catalog refresh or a chat request.
- A local copy can use an exact visible folder name. A reply such as
  “marked” can resume an outstanding selection request only from a parsed
  user command. It requires fresh marks and review in the original panels.
  Model text supplies neither file identities nor permission to copy.
- A new draft, panel change or account change invalidates pending work.
  Transfers check local identities before handing off to the copy/move
  service. Tree checks cost time and memory and cannot make subsequent
  filesystem access atomic.
- The app must maintain OAuth verification, session rotation, revocation,
  service compatibility and bilingual failure messages. The user chooses
  the provider. There is no automatic failover.
- Folder inventories, document excerpts, direct actions and multi-step
  plans require separate controls and review before they can be enabled.
  A normal chat request grants none of these permissions.
