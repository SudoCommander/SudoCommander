# Changelog

## 0.10.4 beta — 2026-12-25

- Press **Tab** to switch panes after using toolbar controls or typing
  in Copilot. Your draft stays in the sidebar.
- Place the cursor on a file and type `Copy the file as Minutes.pdf`
  to copy a PDF under a new name. Check the destination and confirm once.
  The original stays in place. Orange marks take priority over the cursor.
- Ask Copilot to rename the copy or a ZIP you just created. A single
  filename suggested in conversation can be used with one click after
  you check the preview. These operations need no folder list.
- Put names with spaces in quotation marks. Copilot rejects model
  suggestions that use only part of a quoted filename.
- Search by name and create a ZIP from the results. Copy a folder by
  name or choose one when Copilot needs clarification. You can also
  view files, edit text and switch panes from the sidebar.
- Review document excerpts and sources before sending a question.
  The document preview handles selection changes and offers local OCR
  for more scanned pages.
- Opening Copilot with ChatGPT selected restores your saved account.
  Ordinary questions can include up to three recent exchanges with the
  same model. Choose **Offline** to use local commands without a model.
  See the [Copilot guide](docs/copilot.md) and [privacy details](SECURITY.md).

## 0.10.2 beta — 2026-12-23

- Use **Help** to report a bug, suggest an improvement or ask a question
  in English or German. Review the form in your browser before submitting
  it. Without GitHub access, choose **Copy Template**.
- Find [known issues](ISSUES.md), the GitHub project and
  [confidential reporting instructions](SECURITY.md#reporting-a-vulnerability)
  directly from **Help**.
- The window title and About panel now show the version and beta label
  without the internal build number. Opening the bug form from the app
  shares the displayed version and macOS version with GitHub.

## 0.10.0 beta (116) — 2026-12-23

This first public beta runs on Apple Silicon Macs with macOS 14 Sonoma
or later. It includes the changes since the internal 0.9.0 build and
the fixes originally planned for 0.9.1.

Try new workflows on copies of your files first. Read the
[data safety notes](ISSUES.md#data-safety) before you start.

### Added

- Open the optional **Copilot** sidebar with `⌃⇧P`. It understands English
  and German commands locally, without an account. Try “Select chapter 6”
  for `Chapter_06.md`. When several files match, choose one from the menu.
- Select and copy files in one request, or type “Zip all PNG files” to
  pack the matching visible files into the opposite folder. In direct
  mode, local copies and ZIPs can start as soon as you submit the command.
  Moves, copy conflicts and model suggestions still need a decision.
- Preview a batch rename, inspect a folder inventory or review a plan to
  organize files. Plans require a separate confirmation even in direct mode.
- Optionally connect ChatGPT, an API or a local model. If ChatGPT is your
  saved provider, you can open Copilot and run local commands without
  accessing the Keychain. **Load ChatGPT Account** keeps your draft for
  you to send separately.
- Review document excerpts before sharing them with a model. Follow the
  references in a reply and export a report as Word, Excel or Markdown.
  See the [Copilot guide](docs/copilot.md) and [privacy details](SECURITY.md).
- Search by exact filename with `name:"My report.pdf"`. Copilot can also
  search the active folder by name or extension and include subfolders.
- Track a long search below each pane's search field. See elapsed time,
  matches and, during a folder scan, the path and number of entries
  checked. Content searches show a percentage once the file count is
  known. Press `Esc` to stop and keep partial results, then `Esc` again
  to clear them.

### Changed

- Directory comparison distinguishes matches by name and size from verified
  file contents. Synchronization reports skipped entries and rechecks files
  against the preview before applying changes.
- On SSH servers, `F2` and `F6` use SFTP for renaming and moving.
  If the server refuses a rename, the app stops that attempt without
  retrying through the shell. If the reply is lost, check both paths
  before retrying.
- The delete prompt identifies the source panel and selected items.
  Selections mixing Trash and permanent deletion need separate operations.
- The guided tour includes Copilot. More controls and status messages use
  the selected English or German language, including accessibility labels.

### Fixed

- Local copies and moves recheck pending sources after progress updates
  and conflict dialogs. If a replacement is detected, the app leaves it
  in place and reports which part of the transfer succeeded.
- Copilot can copy files it can reliably identify from local exFAT
  folders to APFS. When a destination lacks exclusive rename support,
  the app explains why a plan, report export or batch rename cannot
  proceed safely.
- Copy and move detect conflicting names within a batch. New SFTP uploads
  stop if another client has taken the chosen name. Dropping files onto an
  SSH panel no longer copies them to a matching local path.
- Connection history strips passwords from server addresses. SMB connections
  can open a requested subfolder inside a mounted share.
- The text editor attaches overwrite warnings to the document being edited.
  Saving through a verified remote text link updates its target. If the
  server cannot verify the file, the preview stays read-only.
- `F3` and `F4` follow local links and Finder aliases to the original
  text file. `⌘G` and `⇧⌘G` step through matches in the viewer and editor.
- Hex editing keeps the active byte in view. Searches reflect unsaved edits
  and stop when the inspector closes. An interrupted save keeps the optional
  backup if one was made.
- Renaming a recursive search result updates the listing. Archive and SSH
  searches filter the current folder even after a local content search.
- ZIP creation handles changing file identifiers on exFAT. Extracting a
  gzip file writes to a temporary file before placing it at the destination.
- The release build removes debug paths that could reveal the build
  computer's folder names.

## 0.9.0 — 2026-11-08 (internal)

The first Developer ID signed and notarized build was distributed for
private testing. It introduced the two-pane workflow with tabs and
keyboard commands, recursive search, directory comparison and sync,
the hex inspector, SSH/SFTP, SMB and archive browsing. English and
German interfaces included a guided tour and an optional update check.
