# METHODOLOGY.md

Methodological guardrails for SudoCommander, an **app project with an Xcode
target** (not a SwiftPM package). The decisions behind them are recorded as
ADRs (`docs/adr/`).

## 1. The check chain is mandatory

```bash
just check     # SwiftLint, tests and release-script tests — after EVERY code change, before every commit
just prepush   # plus tests with coverage, coverage gate, string-catalog check,
               # DocC gate and gitleaks — before every push
```

A task is only done once `just check` is green. The GitHub CI must never turn
red unexpectedly — hence `just prepush` **before** the push, not after.
Results are awaited before pushing.

## 2. Testing is mandatory, not optional

- **Every bugfix** gets a regression test that would have reproduced the
  failure. **Every feature** gets at least one test.
- **Behavioural, not implementation-bound**: tests cover observable
  behaviour, not internal structure.
- **Naming**: `test_<unit>_<condition>_<expectation>()`.

```swift
func test_CopyItems_Resolver_Overwrite_Directory_MergesInsteadOfReplacing() async throws {
    // Given: source and destination folders with partly identical names
    // When:  copying with .overwrite
    // Then:  what exists only in the destination is preserved
}
```

- **Assert language-independently**: since localisation, tests must not
  hard-code German output. Assert against the same `String(localized:)`
  resolution, otherwise they break in English mode.
- **Test fixtures never reach the user's Trash**: the test bundle's principal
  class (`TestTrashGuard`) redirects `FileManager.trashItem` for items in the
  temp folder into a private folder that is removed after the run. Fixtures
  therefore live in the temp folder, and new trash paths go through
  `trashItem` (or an injected closure), not around it.
- **UI-adjacent logic** is pulled out of the view and tested as a pure
  function (e.g. `preferredAppCopies`, `prepareControlDirectory`) instead of
  building XCUITests.

## 3. Ratchets — thresholds may only improve

| Ratchet | Value | Rule |
|---|---|---|
| Line coverage | ≥ 50 % | raise only, never lower (`scripts/coverage_check.sh`) |
| SwiftLint `file_length`, error threshold | 1070 code lines | lower only (target 1000); comment-only lines are not counted (ADR 0015) |
| SwiftLint `type_body_length`, error threshold | 896 lines | lower only (target 800) |

Do not accumulate warnings. If a file grows past the threshold, split it —
do not raise the threshold.

## 4. Secrets policy

No tokens, passwords or keys in the code — and no internal infrastructure
details (server domains, IPs, internal paths, local user names) in files or
commit messages. `gitleaks` runs as a pre-commit hook and in CI.

The app stores no credentials of its own: SSH uses `~/.ssh/config` and the
ssh-agent, SMB the macOS login dialog.

## 5. Logging and output

**No `print()` in production code.** The app currently forgoes logging
entirely by design; errors reach the user via `statusMessage` or `NSAlert`. If
diagnostic logging becomes necessary, it goes through `os.Logger` with the
subsystem `io.github.sudocommander.SudoCommander` — never `print()`.

User-visible text always goes through the string catalog (`String(localized:)`
or SwiftUI literals), never as a raw string. Careful: `Text(variable)` and
`Text(cond ? "a" : "b")` use the **verbatim** initialiser and are NOT
localised — use `Text(LocalizedStringKey(…))` there.

## 6. Error handling

- Error types are dedicated types with `LocalizedError`, not an opaque `Error`
  at API boundaries.
- Batch operations do not abort on the first error but aggregate
  (`FileOperationBatchError`) — the user sees what succeeded and what did not.
- **Never derive a sentinel from a localised string.** A `switch` over display
  text breaks as soon as the language changes; that is what typed enums are
  for (`OperationKind`).
- At the UI boundary, errors are translated into readable, localised messages.

## 7. Concurrency

- `async/await` by default; `@MainActor` for view models and AppKit interop.
- **Never** `DispatchQueue.main.sync` (deadlock risk).
- Long-running I/O (directory listing, copying, network) belongs off-main —
  `NSBrowser` delegates and `viewDidLoad` paths must not block.
- Cancellation checks more than `Task.isCancelled`: on mode switches, also
  check the relevant state against its value from before the `await` before
  writing to shared state (generation-counter pattern).

## 8. File operations — safety rules

These rules take precedence over convenience:

1. **An existing folder or its contents are never deleted.** Overwriting onto
   a folder is a merge (ADR 0003).
2. **A file never replaces a folder** (folder protection).
3. **Write first, then replace**: copies go through a temp sibling with an
   atomic rename; the old destination is removed only after a successful
   write — on abort the original stays untouched.
   **Remote file-to-directory exception (ADR 0014):** portable rename cannot
   atomically perform this type change. Complete staging and an original
   snapshot before retirement; pre-publication failures preserve the final
   original. Once publication starts, retain recovery data on any incomplete or
   uncertain outcome, report that the destination may be partial, and never
   speculate with rollback/retry. This exception does not weaken existing-folder
   protection or the atomic publication rule for regular files.
4. **Trash before delete**, where the volume has one; permanent deletion only
   where there is none, and only after explicit confirmation.

The directory synchronizer is the deliberate exception to rules 1 and 2: it
may replace a destination folder and delete destination-only entries, but
only for entries the user ticks; such entries start unticked.

## 9. Versioning and releases

The app has used semantic versioning since 0.8.0. New features raise MINOR
and fixes raise PATCH. The 0.9.0 build was signed with a Developer ID and
notarized for internal testing. The fixes planned for 0.9.1 are included in
0.10.0. Keep the beta label until
1.0.0, after acceptance on macOS 14, a few weeks of public testing without a
serious bug report and a review of which limitations to fix or document.

Set `MARKETING_VERSION` in the Xcode project. Increment the app target's
`CURRENT_PROJECT_VERSION` by one for each new build. From 0.10.2 onward
the build number stays in the bundle metadata. The title, About panel
and feedback form use the marketing version and the release stage from
`AppViewModel.releaseStage`, for example “0.10.2 beta”. Leave the stage
empty for a final release.

Keep the version numeric and use tags of the form `vX.Y.Z`. The update
checker compares numeric version components, ignores the build number and
orders a prerelease suffix before the corresponding final version. It reads
GitHub's `releases/latest`, which omits drafts and prereleases. Publish even
a public beta as a regular GitHub release so users can discover the update.

### Test builds

With `PUBLIC_RELEASE` unset or `0`, the scripts skip notarization. A local
`sudocommander.testSigningIdentity` Git setting pins the Developer ID
Application certificate for private app and DMG builds. Both scripts check
the signature against the fingerprint and stop if the identity is missing.
Without that setting, an explicit `DEVELOPER_ID_APPLICATION` applies.
Without either, only the app is signed, ad hoc. Gatekeeper can still block
downloaded test packages. Keep the public release credentials separate.

### Public releases

1. Confirm the candidate version and build number. Prepare the user-facing
   [changelog](CHANGELOG.md) and [known issues](ISSUES.md) for this version
   as described in [ADR 0021](docs/adr/0021-changelog-and-issues-per-release.md).
   Run `just prepush` and wait for every check to pass.
2. Only when ready to submit to Apple, set `PUBLIC_RELEASE=1`,
   `DEVELOPER_ID_APPLICATION` and `NOTARY_KEYCHAIN_PROFILE` in the release
   environment. Run `./build_release_app.sh`, then `./build_dmg.sh`.
   The scripts sign each artifact, submit it to Apple and attach the
   accepted ticket. Keep the debug symbols and logs outside the package.
3. Check both tickets, signatures and Gatekeeper assessments. Inspect the
   disk image and packaged app for local paths. Test the final package on
   macOS 14 and current macOS. Record the SHA-256 of `SudoCommander.dmg`.
4. Finalize the dated release notes. Check the source snapshot and its
   images for private information. Run `just prepush` in the reviewed
   snapshot before publishing it and the matching numeric tag.
5. Attach the verified DMG to the release. Use `--notes-file` for the
   release text. Check the build jobs, the download checksum and the
   version and link returned by `releases/latest`. Test installation
   from the downloaded image on a clean Mac with quarantine intact.

## 10. Git commits

- **Language**: English. Imperative, first line ≤ 72 characters.
- **The body explains the why**, not the what — including the gate results.

## 11. Recording decisions (ADRs)

Architecture and process decisions go into `docs/adr/NNNN-title.md`
(template: `docs/adr/0000-template.md`). Accepted ADRs are never deleted or
rewritten; a change gets a new ADR that names what it supersedes or amends
(see ADR 0022).

## 12. Independent review

Changes relevant to security or architecture get an independent second review
before the merge. Every finding is assessed — not adopted unchecked; reviewers
err too.

## 13. CI

GitHub Actions: lint, build, tests, the string-catalog check, the
release-script tests and the DocC check on macOS 15 runners, plus a
release-build smoke on macOS 15 and gitleaks on Linux. No merge on failure. The coverage gate runs locally in `just prepush` (CI does
not measure coverage).
