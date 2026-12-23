# ADR 0011: Apple Events permission under Hardened Runtime

- **Status**: Accepted
- **Date**: 2026-09-22
- **Amends**: ADR 0001's statement that there is no entitlements file;
  the decision to leave App Sandbox disabled remains in force.

## Context

Release builds enable Hardened Runtime. The existing Get Info command sends
Apple Events to Finder using NSAppleScript. NSAppleEventsUsageDescription
explains that request to the user but does not authorize a hardened app to
request automation access.

## Decision

Sign SudoCommander with only the `com.apple.security.automation.apple-events`
entitlement, in both Xcode and the manual release signing step.

## Rationale

This restores an existing feature while retaining Hardened Runtime. Removing
Hardened Runtime would weaken the release and prevent the intended notarization
workflow. Enabling App Sandbox would be a separate, incompatible policy change.
The user still grants or denies Finder automation through macOS.

See Apple's [Apple Events entitlement documentation](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.automation.apple-events).

## Consequences

Unsigned Debug tests cannot establish that release automation works. Verify the
embedded entitlement in the signed artifact and exercise Get Info on the
release app during manual acceptance, including denied authorization.
