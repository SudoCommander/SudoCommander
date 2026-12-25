# Known issues

These limitations apply to **SudoCommander 0.10.4 beta**. Try new workflows
on copies of your files first. Report reproducible problems through
**Help → Report a Bug** or the
[GitHub bug form](https://github.com/SudoCommander/SudoCommander/issues/new?template=bug.yml).
For security problems, follow [SECURITY.md](SECURITY.md). Leave private
paths, account details and document contents out of public reports.

## Data safety

- **Batch copy and move.** Closing a conflict dialog can reveal that
  a pending source has changed. Check both panes and the reported count.
  Completed transfers remain in place. If a move between volumes stops
  during cleanup, check the destination copy before retrying.
- **Moving a folder between volumes.** Pause other writers first. A file
  added or changed after the final check can be deleted from the source
  without its latest contents reaching the destination. For a folder
  that is still in use, copy it, verify the copy and remove the original
  only after other programs have stopped writing.
- **Undo and deletion.** File operations have no general `⌘Z` undo.
  Restore items from the Trash in Finder. On SSH servers and volumes
  without a Trash, `F8` deletes permanently after a warning.
- **Concurrent changes.** Synchronization and the remote text editor
  recheck file information before writing. Another program can still
  change a file between the last check and the write. Pause other writers
  and run a fresh comparison or reopen the file after an external change.
- **Hidden recovery files.** If replacement or recovery fails, the old
  version can remain under a hidden name starting with
  `.sudocommander-inprogress-` or `.sync-backup-`. Check the reported
  paths and use `⌘⇧.` to show hidden files before retrying. Incomplete
  synchronization copies can start with `.sync-tmp-`. A failed ZIP or
  gzip cleanup can also leave a `.sudocommander-archive-….tmp` file
  without a warning. Verify both versions before removing anything.
- **File permissions and tags.** Some volumes, including exFAT, cannot
  preserve all macOS metadata. If the file system silently drops permissions
  or access control lists, the copy can finish without a warning.
- **Names that look identical.** Some network volumes accept two Unicode
  spellings of the same visible name. Copy and move reject detected pairs.
  Other commands, including Rename, Move to Trash and View, may still
  address the wrong entry. Give the files distinct names on the server
  first. This risk was identified in code review.

## Copilot

- **File references.** For a single file, an orange mark takes priority
  over the blue cursor. Clear any unwanted marks first. Copilot remembers
  only the latest unambiguous file result in the conversation. After
  changing folders or replacing a file, select the intended file again.
  Check both names and the destination before approving a suggestion.
- **Names and extensions.** A new name without an extension keeps the
  original extension. Use F2 to change the extension. Put names that
  contain words such as “and” in quotation marks.
- **Panel scope.** Most commands require two local folders and no active
  recursive search results. A new search can replace completed results in
  the active panel. Local selection commands can still work with a network
  folder opposite. Selecting a file by name considers visible regular
  files in the active panel. If several match, choose the intended file.
- **Direct mode.** Submitting a local copy or ZIP command can start it
  immediately. Check the active panel, filter and destination first.
  Approving a move preview starts the move without another dialog.
  Copy conflicts, model suggestions and multi-step plans still need
  a decision.
- **Folder inventories.** An inventory can include names outside the
  current filter when you choose a whole folder. It can omit files and is
  limited to 250 entries. Automatic exclusions cannot identify every
  sensitive name. If you allow typed folder requests to send lists without
  review, check the selected scope and recipient before submitting.
- **Documents and answers.** Text extraction can miss content or include
  text outside the visible page, such as presentation notes. OCR and
  model replies can contain errors. Inspect the excerpts before sending,
  then check the references against the original documents.
- **Interrupted plans.** Plans support up to 24 steps and 250 changes,
  including new folders. Moves within a plan require the same volume.
  A stopped plan or batch rename can leave completed changes in place.
  Check the results before retrying.
- **Concurrent file changes.** During a batch rename, move or report
  export, another process with write access could substitute a file
  between verification and the operation. Use a dedicated local folder
  where no other process changes the files. Check the source, destination
  and exported report if an operation stops unexpectedly.
- **Volume support.** Some exFAT volumes report inconsistent identifiers
  for newly created files. If Copilot cannot reliably identify a file,
  it omits it from the inventory and may refuse to preview a batch rename.
  If the destination cannot prevent overwriting an existing file during
  a rename, Copilot stops multi-step plans, report exports and batch
  renames before writing. Work on verified copies in an APFS folder.
  Copilot also refuses to create a ZIP if the volume cannot guarantee
  that an existing archive will be preserved.
- **Keychain prompts.** Opening Copilot with ChatGPT selected restores
  your saved account and can trigger a Keychain prompt. Choose **Offline**
  before closing Copilot to skip this step next time. Local commands
  remain available if you cancel. See the [Copilot guide](docs/copilot.md).

## SSH, SFTP and network shares

- **Server compatibility.** Listing a folder requires the server's
  `find` to support `-printf`. Some BSD hosts and NAS devices lack this
  option. If the server cannot verify a remote text file, `F4` can offer
  only a preview. Saving through a verified text link updates its target.
- **Moves and renames.** `F2` and `F6` require an SFTP rename on the
  same server. The server must reject attempts to rename over an existing
  file. Moves across file systems can fail. Other items in a batch may
  still move. A lost reply leaves the result uncertain. Check both paths
  before repeating the command.
- **Uploads.** Uploading a new file requires SFTP support for hard links.
  Replacing a file requires support for atomic replacement. A group of
  names differing only in case can be refused even if the server accepts
  both. Upload them separately only after checking the server's naming
  rules. A partial upload can leave an incomplete folder that only its
  owner can access.
- **Server panels.** Use `F5` for transfers between a server and this
  Mac. To move a file, verify the copy before deleting the source.
  Transfers between two servers, drag and drop, clipboard transfers,
  Duplicate, Get Info, recursive and content searches, Synchronize
  Directories and Open Terminal Here are unavailable in SSH panels.
- **SMB shares.** A server address without a share name can select the
  first mounted share. If macOS provides only the volume name, two
  shares of the same name can be confused. An unavailable subfolder can
  open the share root instead. Verify the mounted path before writing.
- **Slow volumes.** Opening a linked folder in the column navigator or
  reading a file in the hex inspector can stall the app. A pending
  folder-size calculation can delay later sizes in the same panel even
  after you change folders.

## Comparison, search and viewing

- **Comparing directories.** Quick comparison matches regular files by
  name and size. Use **Compare Directories (Verify Content)** to check
  local file contents. Both modes compare subfolders by name only. Use the
  synchronization preview to examine their contents.
- **Case differences.** When either side is case-sensitive, synchronization
  skips names that differ only in case and shows a warning. Rename one
  side first. On case-insensitive volumes one-way synchronization adopts
  the source spelling. Two-way synchronization keeps each spelling.
- **Special files.** Synchronization can skip an entire new folder that
  contains a socket or another special file. Check the comparison warnings.
  A regular `F5` copy skips the special file and reports it.
- **Recursive searches.** The list is limited to 10,000 hits. Check the
  tooltip or path bar to distinguish files with the same name. Name
  searches can miss items in folders excluded from Spotlight indexing.
  Turn on **Show Hidden Files** with `⌘⇧.` to search the file system
  directly. This also includes hidden entries.
- **Large text files.** The built-in text viewer and editor load files up
  to 8 MiB. Use `⇧F3` to preview the first 8 MiB of a larger text file.
- **Archives.** Archive panels are read-only. Filter the current listing,
  then copy a file out with `F5` before opening it. Extracting a ZIP can
  turn a literal backslash in a filename into a folder separator.
- **Tile view.** A drop onto the grid copies to the panel's current folder.
  Use list view to drop onto a specific folder, move with `⌘` or access
  **Open With**. Find **Get Info** in the context menu of a local item.
