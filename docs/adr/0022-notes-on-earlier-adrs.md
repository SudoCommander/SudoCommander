# ADR 0022: Notes on earlier ADRs at the first public release

- **Status**: Accepted
- **Date**: 2026-11-08

## Context

Accepted ADRs are not rewritten (METHODOLOGY §11). Before the repository went
public with 0.9.0, a review of the documentation found statements in earlier
ADRs that no longer describe the current state.

## Decision

The earlier ADRs stay as written; this ADR records where they are outdated.

## Rationale

Rewriting accepted ADRs would blur what was decided and when. One list keeps
the history intact and tells a reader where the present differs.

## Consequences

- **ADR 0001** says the app ships with no entitlements file. Since ADR 0011
  the app is signed with one entitlement, Apple Events for Finder's Get Info;
  App Sandbox stays off. "METHODIK §8" there means METHODOLOGY.md §8 (file
  operations).
- **ADR 0004** lists `/usr/bin/zip`, `mount_smbfs` and Foundation Models among
  the system capabilities. ZIP archives are packed and read with the system
  `tar`, SMB shares are mounted by macOS through `NSWorkspace.open`, and
  Foundation Models left the app with the AI features (ADR 0010).
- **ADR 0011** expects macOS to ask whether SudoCommander may control the
  Finder, and an acceptance step with denied authorization. The Get Info
  script sends the Finder only `activate` and `open information window`. On
  macOS 14.8.7 no consent prompt appeared, also after resetting the permission
  and relaunching (tested 2026-11-08), so the denied case cannot be provoked.
  Whether other macOS versions ask is untested. The entitlement stays
  necessary: the Hardened Runtime blocks Apple Events without it.
- **ADR 0012** has the status "Implemented locally; cross-engine review before
  merge outstanding" from its time of writing. The complete remote endpoints
  are part of 0.9.0.
- Records that earlier ADRs cite but that are not part of the repository are
  listed in ADR 0021.
