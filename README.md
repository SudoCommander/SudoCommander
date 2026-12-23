<div align="center">

<img src="SudoCommander/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" height="128" alt="SudoCommander app icon">

# SudoCommander

**Two panes. One keyboard. No detours.**

A fast, native dual-pane file manager for macOS — in the spirit of the classic
Norton Commander, rebuilt with SwiftUI and AppKit.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-native-black)
![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)
![License: MIT](https://img.shields.io/badge/license-MIT-blue)
![Status: beta](https://img.shields.io/badge/status-beta-orange)

[**Installation**](#installation) ·
[Take the tour](#take-the-tour) ·
[Copilot](#copilot) ·
[All features](#features) ·
[Keyboard shortcuts](#keyboard-shortcuts) ·
[Feedback](#feedback)

</div>

<p align="center">
  <img src="docs/images/main-dark.png" width="1200" alt="In the left Conference pane, three PDF files are marked. The offline Copilot on the right previews copying them to Handouts in the other pane.">
</p>

## Why SudoCommander?

Finder is made for browsing. SudoCommander is made for getting work done.

It shows two folders side by side: where your files are, and where they
belong. Mark what you need with `Space`, press `F5` to copy or `F6` to move,
confirm the destination — done. No second Finder window, no dragging across
the screen, no hunting for the destination.

- **Built for flow.** Everyday commands are one keystroke away, and the
  function-key bar always shows the most important ones. The mouse works
  everywhere, too.
- **Search that goes deep.** Filter as you type, search through every
  subfolder, or find text inside PDFs and Office documents.
- **Compare and synchronize.** See at a glance how two folders differ, then
  align them — with a preview before anything changes.
- **Look inside any file.** A hex and text view with search, plus a hex editor
  that saves only the bytes you changed.
- **Local, remote, archived.** Servers from your `~/.ssh/config`, SMB shares,
  and ZIP or tar archives open in a pane next to your local folders. Browse
  them and copy files across; what a server or an archive pane cannot do yet
  is listed under [Remote access](#remote-access-sshsftp-and-smb) and in
  [ISSUES.md](ISSUES.md).
- **Optional [Copilot](#copilot).** Type a command in English or German to
  select files, search subfolders or create a ZIP. Local commands work
  without an account. You choose whether to connect a model.
- **Native Mac interface.** SwiftUI and AppKit, no external dependencies,
  light and dark mode, English and German.

Despite its name, SudoCommander never asks for root privileges. It works with
exactly the file access of your user account — see
[Security and privacy](#security-and-privacy).

> **0.10.2 beta** · Try new workflows on copies of your files first.
> A transfer can stop for an individual file if its source changes.
> Check the reported results before retrying.
> Read the [data safety notes](ISSUES.md#data-safety) before you start.

## Take the tour

<table>
<tr>
<td colspan="2">

### Copy between panes

Mark files with `Space`. `F5` copies them to the other pane, and `F6` moves
them; a dialog shows the destination first, and you can change it. If a file
already exists there, a second dialog shows both versions. You decide:
overwrite, skip, or keep both under a new name.

[File operations →](#file-operations)

<a href="docs/media/copy-between-panes.webp"><img src="docs/media/copy-between-panes.webp" alt="Three PDFs in Downloads are marked with Space and copied to Projects with F5. A dialog compares the existing Conference Talk.pdf with the new one, and Rename keeps both." width="100%"></a>

</td>
</tr>
<tr>
<td width="35%" valign="middle">

### Find anything

Type to filter the current folder or all of its subfolders. Filters combine
freely, for example `>100MB`, `ext:pdf,md` or `>2026-01-01`. `⌥F7` searches
inside files: plain text, PDF, Word, Excel, PowerPoint and OpenDocument.

[Search →](#search)

</td>
<td width="65%">
  <a href="docs/media/find-anything.webp"><img src="docs/media/find-anything.webp" alt="A search for >100MB lists four large files from different subfolders. A content search for the word launch then finds eleven files, among them PDF, Word, HTML and Markdown." width="100%"></a>
</td>
</tr>
<tr>
<td colspan="2">

### Compare folders

`⌘\` compares both panes. Colored dots mark files that exist on one side
only or that differ. The differences are already marked, so `F5` copies them
without any marking by hand.

[Compare & synchronize →](#compare--synchronize)

<a href="docs/media/compare-folders.webp"><img src="docs/media/compare-folders.webp" alt="A website folder is compared with its backup. Dots mark the differences, F5 copies them, and a second comparison leaves only the two files that exist in the backup alone." width="100%"></a>

</td>
</tr>
<tr>
<td width="35%" valign="middle">

### Synchronize folders

`⌥⌘\` plans a sync: left to right, right to left, or both ways, including
subfolders. The dialog lists every action before anything is copied. Untick
what should stay as it is.

[Compare & synchronize →](#compare--synchronize)

</td>
<td width="65%">
  <a href="docs/media/synchronize-folders.webp"><img src="docs/media/synchronize-folders.webp" alt="The Synchronize Directories dialog lists five new files and three replacements before anything is copied." width="100%"></a>
</td>
</tr>
<tr>
<td width="35%" valign="middle">

### Archives like folders

`Return` opens a ZIP or tar archive like a folder. Browse it and copy entries
out with `F5`; an archive pane is read-only. `Backspace` takes you back out.

[Archives →](#archives)

</td>
<td width="65%">
  <a href="docs/media/archives-like-folders.webp"><img src="docs/media/archives-like-folders.webp" alt="Return opens Team Offsite.zip like a folder. The tab shows the archive name, a subfolder opens, and Backspace leads back out." width="100%"></a>
</td>
</tr>
<tr>
<td width="35%" valign="middle">

### Hex and text inspector

`⇧F3` shows any file as hex and text. Search for text or for bytes such as
`49 44 41 54`. In edit mode you overwrite bytes in place. `⌘S` writes only the
changed bytes and can keep a `.bak` copy.

[View & edit →](#view--edit)

</td>
<td width="65%">
  <a href="docs/media/hex-inspector.webp"><img src="docs/media/hex-inspector.webp" alt="The hex view of a PNG file finds the bytes 49 44 41 54 (IDAT). In edit mode one byte changes, and saving offers to keep a .bak backup." width="100%"></a>
</td>
</tr>
<tr>
<td width="35%" valign="middle">

### Select by pattern

`+` marks all files that match a pattern, such as `*.pdf`. `-` unmarks files
by pattern. `*` inverts the selection of files.

[Selection & marking →](#selection--marking)

</td>
<td width="65%">
  <a href="docs/media/select-by-pattern.webp"><img src="docs/media/select-by-pattern.webp" alt="The pattern *.pdf marks all five PDFs in Downloads, and * inverts the selection to the other files." width="100%"></a>
</td>
</tr>
</table>

**Also in the box:**

- **[Remote folders](#remote-access-sshsftp-and-smb)**: SSH servers from your
  `~/.ssh/config` and SMB shares open in a pane. SudoCommander never stores
  passwords.
- **[Tabs](#tabs)**: each pane has its own tabs. They come back after a
  restart.
- **[Column Navigator and Places](#navigation)**: browse deep folder trees in
  columns. Jump to your home folders, drives and network shares.
- **[Viewer and editor](#view--edit)**: `F3` shows text, PDF and Office
  documents. `F4` edits text and keeps its encoding.
- **[Checksums](#file-operations)**: SHA-256 for the selection. For a single
  file, a checksum on the clipboard is compared automatically.
- **[Drag and drop](#file-operations)**: between local panes and with Finder.
- **[Keyboard help](#keyboard-shortcuts)**: `F1` lists the shortcuts. The
  mouse and the context menu work everywhere, too.
- **[Finder integration](#miscellaneous)**: right-click in Finder and choose
  **Services → Show in SudoCommander**.
- **Light and dark, English and German**: the appearance follows the system
  or your choice in the View menu. English is the default; the Language menu
  switches to German and back (the app restarts).

## Installation

**[Download SudoCommander 0.10.2 beta](https://github.com/SudoCommander/SudoCommander/releases/download/v0.10.2/SudoCommander.dmg)**
for Apple Silicon Macs running macOS 14 Sonoma or later. Both the app and
the disk image carry a Developer ID signature and an Apple notarization ticket.

1. Compare the download's SHA-256 checksum with the
   [release notes](https://github.com/SudoCommander/SudoCommander/releases/tag/v0.10.2).
2. Open `SudoCommander.dmg`, drag **SudoCommander** to **Applications**
   and eject the disk image.
3. Open the app from **Applications**. If macOS blocks it, leave your
   security settings in place and follow the [installation guide](INSTALLATION.md).

The optional [update check](#security-and-privacy) compares version numbers
at launch. While the repository is private, download links require access
and the app cannot discover new releases automatically. For a private test
you can also use the verified disk image supplied by the organizer.
To check your installed version, open **SudoCommander → About
SudoCommander**.

## Features

### Copilot

Press `⌃⇧P` to open the sidebar. It starts **Offline** and remembers your
provider choice. In two local folders, try these commands with test files.
Review the preview and press `⌘↩` to submit. Return alone adds a new line
in the main prompt.

| Type | What to expect |
|---|---|
| `Select chapter 6` | Select a visible file such as `Chapter_06.md`. Choose one if several match. |
| `Open folder Workshop` | Open the named folder in the active pane. |
| `Find file Agenda.pdf` | Search the active folder and its subfolders by filename. |
| `Select all PDF files and copy them` | Copy matching visible files to the other pane in one request. |
| `Zip all PNG files` | Pack the matching visible files into one archive in the opposite folder. |

With **Direct mode** enabled, submitting a local copy or ZIP command can
start work immediately. Approving a move preview starts the move without a
second dialog. Check the direction first. Copy conflicts, model suggestions
and multi-step plans still need a decision.

**Before connecting a model**, read [Copilot and privacy](SECURITY.md#copilot-and-privacy).
With a provider selected, an unrecognized command can become a question
sent to that provider. Folder lists and document excerpts have separate
permissions. For more examples, see the [German Copilot guide](docs/copilot.md).

### Dual-pane interface
- Two independent file panes side by side
- Active pane highlighted in color, switch with `Tab`
- Movable divider between the panes
- Three views: standard table, larger list, or tiles

### Tabs
- Its own tab bar per pane
- New tab (`⌘T`), close tab (`⌘W`)
- Tabs and the most recently opened folder are saved and restored on launch

### Navigation
- Cursor via arrow keys, `Page ↑/↓`, `Home`/`End`
- `Enter` opens a folder, or opens a file in its default app; `Backspace` or
  `⌘↑` moves one level up
- `Enter` on a shell script (`.sh`) that you may execute runs it in a new
  Terminal window, in the script's folder
- Back/forward per tab (`⌘←` / `⌘→`)
- Typing jumps to the file: letters typed in quick succession move the cursor
  to the first name starting with them (case- and accent-insensitive);
  `+` `-` `*` continue a name once you have started typing it
- Breadcrumb path in the title bar: click a folder to go there; click the
  free space to its right, or press `⇧⌘G`, to type a path; `Tab` completes
  folder names
- A copy button next to the title-bar path (tooltip "Copy Current Path")
  copies the active folder's path
- Column Navigator: a Finder-style column browser in every pane for clicking
  through deep folder trees
- **Places** menu (`⌥F1` / `⌥F2`): Home, Desktop, Documents, Downloads and
  Applications, cloud folders, drives and network shares; eject external
  drives right from the menu

### File list
- Native table with the columns Name, Size, Date Modified, Kind
- Sort by name, date modified, kind or size via the ↑↓ menu, or by clicking a column header; columns can be reordered with the mouse and resized – the layout is saved
- The size column shows the logical size; its tooltip and the status line
  also show the size on disk (what deleting actually frees)
- File icons and "hidden" markers; each pane shows the free space of its
  volume
- Marking a folder computes its size
- Show/hide hidden files (`⌘⇧.`)
- Tooltip with the full name only when it is truncated
- Panels follow files that other programs add, remove or rename on local
  volumes (about half a second after a Terminal command or a download);
  `⌘R` reloads on demand, for example on a network mount or for the size of
  a file that is still growing

### Selection & marking
- Single click: set the cursor, clear existing marks
- `⌘`-click: mark/unmark an individual row
- `⇧`-click: mark a contiguous range
- `Space`: toggle the mark at the cursor and move down one row
- `⌘A`: select all ↔ clear selection (toggle)
- `+`: select by pattern (e.g. `*.pdf`; several separated by `;`; a trailing `/`
  matches folders), `-`: deselect by pattern, `*`: invert the selection of
  files (folder marks stay as they are),
  `⌥+`: select all files with the extension of the file under the cursor.
  The keys are recognised by character, so no numeric keypad is needed;
  also in the **Selection** menu
- The status bar shows the item and mark counts

### Search
- Live search per pane, filtering by file and folder names
- Search all subfolders by default or limit the search to this folder.
  A search through subfolders lists up to 10,000 matches.
- For longer searches, check the strip below the search field in each pane.
  It shows matches and elapsed time. As SudoCommander walks the folders,
  you can also see the current path and how many entries it has checked,
  even before the first match. Spotlight reports matches without a scan count.
- When searching file contents, the progress bar appears once the number
  of eligible files is known. The percentage counts files checked.
  A message appears if a network drive stops responding for several seconds.
- Click **Stop Search** or press `Esc` in the search pane to keep the results
  so far. Press `Esc` again to clear them. After a search finishes, hover
  over the match count for the full summary if space is tight.
- Use `name:README.md` for the whole filename, ignoring case. Quote names with spaces as `name:"My file.md"`.
  Add `kind:file` to exclude folders.
- Power syntax: `*.pdf`, `ext:pdf,docx`, `>5MB`, `<100MB`, `>2025-01-01`, `kind:folder`, `"quoted phrases"`
  (sizes in binary units: 1 KB = 1024 bytes, 1 MB = 1024 KB)
- Two icon buttons next to the search field: **Aa / document with magnifier** switches between names
  and file contents, **folder / indented list** between this folder and all subfolders (tooltips explain both)
- Find text in files: the names/contents button (or `⌥F7`, or `text:"…"`),
  combinable with the syntax above; a name search without hits offers the content search:
  plain text in UTF-8, UTF-16 (with or without BOM), ANSI/Windows-1252 and ASCII; Word, Excel,
  PowerPoint (docx/xlsx/pptx), OpenDocument, RTF and PDF with a text layer; legacy .doc/.xls by
  byte scan. Case-insensitive; local folders only. Opening a hit in a built-in viewer (F3, or F4
  for text) shows its find bar at the first match (PDF: all matches highlighted); other formats
  open in Quick Look or their app, and with Enter the term is put on the macOS find pasteboard,
  so ⌘G finds it there
- Focus the search field with `⌘F`

### Compare & synchronize
- Compare Directories (`⌘\`, the same key shows as `⌘#` on a German
  keyboard): colored dots mark entries that exist only on the
  left, only on the right, or differ in kind or size; the differences are
  marked for copying. `⌘⇧\` also compares same-size files by checksum.
  Folders are compared by name only, not inside
- Synchronize Directories (`⌥⌘\`, local folders): left → right, right → left or both ways,
  optionally including subfolders; a preview lists every action (new, replace)
  before anything is copied. Same-size files are compared by modification
  date, or by SHA-256 for an exact result; in one
  direction, entries that exist only in the destination can be moved to the
  Trash (mirror). Entries that would replace a folder, remove a
  destination-only entry or overwrite a newer file start unticked

### View & edit
- F3 views the file: built-in viewers for text and source code (up to 8 MB),
  PDF and Office documents (docx/doc/odt), Quick Look for everything else
- F4 edits text files in the built-in editor (the encoding is preserved) and
  opens all other files in their default app
- A symbolic link to a text file opens its target in the viewer and the editor
- Hex/text view (⇧F3) with search: text in UTF-8, UTF-16 and ANSI or hex bytes (`4D 5A`), match count, ‹ › navigation
- Hex editor (overwrite mode): change bytes in the hex view, ⌘Z undo, ⌘S saves only the changed bytes in place, optional `.bak` backup

### File operations
- Copy to the opposite pane, move, rename, duplicate
- Create a new folder, move to the Trash
- **New ▸** creates a text file, a Word document, a Google document link or a
  web link (.webloc)
- If a name already exists in the destination, a dialog asks: overwrite, skip
  or keep both under a new name. Duplicates, new files and archives get a free
  name by themselves. One message lists what failed in a batch
- Overwriting a folder merges it — a folder is never replaced wholesale.
  Inside a merged folder, local copies skip unchanged files (same size,
  modification dates at most two seconds apart), so copying a folder onto its
  backup again transfers only what changed
- Copies keep modification dates, permissions, ACLs, tags and Finder locks
  where the destination volume can store them; the status line says so if
  macOS reports that some of it could not be set. Folders that macOS
  protects, such as Documents, Desktop and Downloads, can be copied as a
  whole
- Drag & drop between local folders: onto the other panel or onto a folder row, from Finder too; a drop copies, `⌘` held moves
  (in the tile view a drop always copies into the pane's folder). Server and archive panes take no drops
- SHA-256 checksum of the selected files (menu): copy in `shasum` format. For
  a single file: verify against an expected value; a checksum on the clipboard
  is compared automatically
- Create a symbolic link or a Finder alias to the selection in the opposite panel (menu)

### Archives
- `Enter` steps into ZIP and tar archives (also `.tar.gz`, `.tgz`, `.tar.bz2`,
  `.tar.xz`) and single `.gz` files; `F5` copies entries out
- **Compress (ZIP)** packs the selection into an archive in the opposite pane;
  **Extract** unpacks into the opposite pane

### Context menu (right-click)
- Rename, copy name, duplicate (`⌘D`)
- Reveal in Finder (`⌘I`); Get Info opens Finder's information window (kind,
  size, dates, permissions)
- Show in Enclosing Folder – for recursive search hits
- Open With, and Open in … for installed development tools (such as Visual
  Studio Code, Cursor or Zed)
- Open Terminal Here (`⌘⇧T`)

### Miscellaneous
- Tooltips show the associated keyboard shortcuts; `F1` shows the keyboard help
- A guided tour on first launch
- Finder integration: right-click a file or folder in Finder → **Services →
  Show in SudoCommander**
- Bilingual interface — English (default) and German
- Light or dark appearance, or follow the system (View menu → Appearance);
  the app's own accent, caption and warning text colors are tuned for WCAG AA
  contrast in both modes

## Function keys

| Key | Alternative | Action |
|-------|-------|--------|
| F1 | | Keyboard help |
| F2 | | Rename the marked item, or the item under the cursor if nothing is marked |
| F3 | `⌘3` | View (built-in viewer or Quick Look) |
| ⇧F3 | | Hex/text view; ⌘F searches text or hex bytes; "Edit" overwrites bytes |
| F4 | `⌘4` | Edit (text in the built-in editor, other files in the default app) |
| F5 | `⌘5` | Copy to the other pane |
| F6 | `⌘6` | Move to the other pane (or rename, if both panes show the same folder) |
| F7 | `⌘7` | New folder |
| F8 | `⌘8` | Move to Trash (on SSH servers and volumes without a Trash: delete permanently after a warning) |
| F10 | `⌘0` | Quit |

On a Mac keyboard the top row controls brightness and volume by default: hold
`fn` for the function keys, or use the `⌘` alternatives.

## Keyboard shortcuts

| Shortcut | Action |
|--------|--------|
| `↑` `↓` (`←` `→` in the tile view) / `Page ↑` `Page ↓` | Move the cursor |
| `Home` / `End`, `⌘↓` | To the start / end of the list |
| `Tab` | Switch the active pane |
| `Space` | Toggle the mark at the cursor and move down one row |
| `Enter` | Open folder / launch file |
| `⌘↑` / `Backspace` | One folder level up |
| `⌘←` / `⌘→` | Back / forward in history |
| `⌘⇧P` | Show the same folder in the other pane |
| `⌃⇧P` | Show or hide Copilot |
| `⌘↩` | Submit the command or confirm the preview in Copilot |
| `⌘A` | Select all ↔ clear selection |
| `+` / `-` | Select / deselect by pattern |
| `*` | Invert the selection of files |
| `⌥+` | Select files with the cursor file's extension |
| `⌘F` | Focus the search field |
| `⌥F7` | Find text in files |
| `⇧⌘G` | Edit the path in the title bar |
| `⌘R` | Reload the active pane |
| `⌘T` / `⌘W` | Open / close tab |
| `⇧⌘W` | Close the window |
| `⌘C` / `⌘X` / `⌘V` | Copy / cut / paste (clipboard) |
| `⌘D` | Duplicate the selection |
| `⌘⌫` | Move to Trash (in a text field: delete to the start of the line) |
| `⌘I` | Reveal in Finder |
| `⌘K` | Connect to a server or network drive |
| `⌘\` / `⌘⇧\` | Compare directories / also by content |
| `⌥⌘\` | Synchronize directories |
| `⌥F1` / `⌥F2` | Places menu of the left / right pane |
| `⌘⇧T` | Open Terminal in the current folder |
| `⌘⇧.` | Show/hide hidden files |
| `Esc` | Cancel a running operation; otherwise reset the jump display, the search (back to name search) or the marking |
| `F1` | Show the keyboard help (`⌘?` opens the Help menu) |

## Remote access (SSH/SFTP and SMB)

SudoCommander uses the system OpenSSH client and your existing
`~/.ssh/config` — it never asks for or stores passwords. Every concrete
`Host` alias in `~/.ssh/config` appears in the connect dialog (`⌘K`); hosts
from `Include` files or wildcard patterns can be typed into its address field
(`myserver`, `user@host:/path`).

Setting up a host, once:

```bash
ssh-keygen -t ed25519 -C "my-mac"        # only if you have no key yet
ssh-copy-id user@server.example.com      # installs the public key on the server
```

Then give it a short alias in `~/.ssh/config`:

```
Host myserver
    HostName server.example.com
    User myuser
    IdentityFile ~/.ssh/id_ed25519
```

Verify in Terminal — this must succeed **without** a password prompt, because
the app runs ssh in batch mode:

```bash
ssh myserver true
```

Afterwards `myserver` is selectable under `⌘K` and in the "Places" menu. Notes:

- **Key-based auth is required.** A host that prompts for a password fails in
  the app with a clear message instead of hanging.
- If your key has a passphrase, unlock it once per session via `ssh-add`
  (macOS keeps it in the keychain with `UseKeychain yes` / `AddKeysToAgent yes`).
- Connections are multiplexed (ControlMaster), so you authenticate once and
  subsequent operations reuse the same connection.

**SMB shares:** enter `smb://host/share` (or `//host/share`) under `⌘K`.
macOS mounts the share and handles the sign-in. A mounted share behaves like
a local folder.

### What a server pane can do

In a pane that shows an SSH server you can browse, view and edit files (`F3`,
`F4`, `⇧F3`), copy to and from this Mac (`F5`), create folders (`F7`), rename
(`F2`), move within the same server (`F6`) and delete (`F8`, permanently
after a warning).

Remote moves and renames require the server to accept an SFTP rename.
Some servers cannot move files between file systems this way. SudoCommander
stops if the request is refused, because a second method could overwrite a
file created in the meantime. If the server's reply is lost, check both
paths before trying again.

Not available there yet: moving between this Mac and a server (copy with
`F5`, then delete the source), copying or moving between two servers, drag
and drop, the clipboard (`⌘C` / `⌘X` / `⌘V`), Duplicate, Get Info, a search
through subfolders or inside files, Synchronize Directories and Open Terminal
Here. The status line says so when you try.

### How remote saves work

Regular-file uploads use staging and exact-path atomic publication instead of
writing directly into the final file. The server must advertise OpenSSH's
`posix-rename` extension for replacements and `hardlink` for new files, and its
filesystem must support the operation. Parent-directory write permission and
space for staging/recovery are required. Unsupported operations fail visibly.
If commit confirmation is lost, the app reports the recovery paths: inspect
those before retrying. A successful save with a cleanup warning remains saved.
See [ADR 0013](docs/adr/0013-remote-file-publication.md) for metadata semantics
and concurrency limits.

Replacing an existing remote file with a folder is **recoverable, not atomic**.
The app first saves the original and uploads the complete tree. If publication
is interrupted, the target can be absent or partial; the error identifies the
original snapshot and staged tree. Inspect them before retrying or recovering
manually. Existing destination folders are merged, never swapped out or deleted.
See [ADR 0014](docs/adr/0014-recoverable-directory-publication.md) for capability,
metadata and concurrency limits.

## Requirements

- macOS 14.0 (Sonoma) or newer
- **Apple Silicon (M-series).** Intel Macs are not supported — the app ships
  as an arm64-only binary.
- Building from source: Xcode 16 or newer (Swift 5 language mode; CI uses the
  default Xcode of GitHub's macOS 15 runner, 16.4 in November 2026)

## Known limitations

- SSH/SFTP listing needs a `find` with `-printf` on the server (standard on
  Linux); BSD hosts and some NAS devices are not supported yet.
- Server and archive panes do not offer every command yet
  ([What a server pane can do](#what-a-server-pane-can-do)).
- Copilot can omit exFAT files it cannot reliably identify. For plans,
  exports and batch renames, work on copies in an APFS folder if the
  volume cannot prevent overwriting an existing file during a rename.
  See [known issues](ISSUES.md) for details.

## Feedback

Use the [GitHub forms](https://github.com/SudoCommander/SudoCommander/issues/new/choose)
to report a bug, suggest an improvement or ask a question in English or German.
Check [known issues](ISSUES.md) first. Use sample files and remove personal
information from screenshots, including the paths in both panes.

Starting with **0.10.2 beta**, the **Help** menu also offers these forms.
Opening the bug form in your browser passes the displayed app version and
the macOS version to GitHub. Review the report before submitting it. If you
do not have repository access, choose **Copy Template** and contact the
person who gave you the app. [Report vulnerabilities privately](SECURITY.md#reporting-a-vulnerability).

**Deutsch** · Ab **0.10.2 beta** findest du unter **Hilfe** die Einträge
**Fehler melden**, **Verbesserung vorschlagen** und **Frage stellen**.
Beim Öffnen des Fehlerformulars erhält GitHub die angezeigte App-Version
und die macOS-Version. Du entscheidest im Browser, ob du die Meldung
absendest. Ohne Zugriff auf das Repository kannst du **Vorlage kopieren**
wählen und dich an die Person wenden, von der du die App erhalten hast.
Melde [Sicherheitslücken vertraulich](SECURITY.md#sicherheitslücken-vertraulich-melden).

## Security and privacy

- SudoCommander intentionally runs **without App Sandbox**, so that file
  operations work without per-folder sandbox grants
  ([ADR 0001](docs/adr/0001-no-app-sandbox.md)). macOS privacy permissions
  still apply. A sandboxed variant with security-scoped bookmarks could be
  added later as a separate target.
- The name does not imply elevated root privileges: the app has only the file
  access of the logged-in user.
- Its only Hardened Runtime entitlement lets the app send Apple Events. It
  sends them for one purpose: to open Finder's Get Info window
  ([ADR 0011](docs/adr/0011-apple-events-hardened-runtime.md)).
- The file manager and local Copilot commands need no account. Optional
  model connections can use credentials saved in the macOS Keychain.
  [SECURITY.md](SECURITY.md#network-connections) covers model requests,
  server connections and the GitHub update check. To disable the launch
  check, run this command while the app is closed.

  ```bash
  defaults write io.github.sudocommander.SudoCommander SudoCommander.CheckForUpdatesEnabled -bool false
  ```

- Reporting a vulnerability: see [SECURITY.md](SECURITY.md).

## Build

```bash
xcodebuild -project SudoCommander.xcodeproj -scheme SudoCommander \
  -configuration Debug -derivedDataPath .DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

Build a private test app and DMG with the Release configuration:

```bash
./build_release_app.sh   # produces dist/SudoCommander.app
./build_dmg.sh           # produces dist/SudoCommander.dmg
```

To sign both with the same Developer ID for future test builds, use
`security find-identity -v -p codesigning` to identify your Developer ID
Application certificate. Run `git config --local sudocommander.testSigningIdentity "<40-digit-hex-fingerprint>"`
once in this checkout. The scripts verify the certificate and stop if
it is unavailable. Update the fingerprint when you renew the certificate.
With no local setting or explicit `DEVELOPER_ID_APPLICATION`, the app uses
an ad-hoc signature. Private builds skip notarization.

For a Developer-ID signed and notarized build, set `PUBLIC_RELEASE=1`,
`DEVELOPER_ID_APPLICATION` and `NOTARY_KEYCHAIN_PROFILE`. The scripts then fail
closed unless the app and the DMG are each Developer-ID signed, notarized,
stapled and accepted by Gatekeeper. The app carries its own ticket, so the copy
dragged out of the DMG does not depend on the DMG's.

In both modes the script removes the debug map from the binary and refuses a
bundle that still contains a path of the build machine. The matching dSYM
lies next to the app in `dist/`; keep it for every build you publish.

```bash
export PUBLIC_RELEASE=1
export DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)"
export NOTARY_KEYCHAIN_PROFILE="SudoCommander-Notary"
./build_release_app.sh
./build_dmg.sh
```

Contributors: run `just bootstrap` once after cloning — it verifies the required
tools and installs the pre-commit hooks. Then `just check` before every commit and
`just prepush` before pushing.

## Documentation

| Document | Contents |
|---|---|
| [INSTALLATION.md](INSTALLATION.md) | Installation, first launch, uninstallation |
| [docs/copilot.md](docs/copilot.md) | German guide to local commands, accounts, analysis and reports |
| [CONTRIBUTING.md](CONTRIBUTING.md) | How to build, test and submit changes |
| [ARCHITECTURE.md](ARCHITECTURE.md) | Architecture, components, invariants |
| [METHODOLOGY.md](METHODOLOGY.md) | Development guidelines: testing, ratchets, release flow |
| [SECURITY.md](SECURITY.md) | Security policy and how to report a vulnerability |
| [docs/adr/](docs/adr/) | Architecture Decision Records |
| [ISSUES.md](ISSUES.md) | Known issues of the current beta |
| [CHANGELOG.md](CHANGELOG.md) | User-facing changes of each release |

## License

[MIT License](LICENSE) · © 2026 hawi42

## Trademarks

"Norton Commander" and "Norton" are trademarks of Gen Digital Inc. (formerly Symantec / NortonLifeLock). SudoCommander is an independent project and is **not affiliated with, sponsored by, or endorsed by** Gen Digital. Any mention of Norton Commander is purely descriptive — it names the classic dual-pane ("orthodox") file-manager style that inspired this app. All other product names mentioned (e.g. Total Commander) are trademarks of their respective owners.
