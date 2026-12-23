# Copilot in SudoCommander

**SudoCommander 0.10.2 beta** · Apple Silicon · macOS 14 or later

Press **⌃⇧P** (Control-Shift-P) or click the sparkles icon to open Copilot
to the right of both file panels. You can type commands in English or
German regardless of the interface language.

Copilot starts **Offline**. You can [try a file command](#try-a-copy-without-an-account)
without signing in. Check the button below the input field before you press
**⌘↩** (Command-Return). Its label tells you what will happen.

[All 28 local actions](#all-28-local-actions) · [Change folders](#change-folders) ·
[Direct mode](#direct-mode) · [Connect a model](#ask-a-model-a-question) ·
[Troubleshooting](#troubleshooting)

> **Use test files for the examples.** If Copilot detects that a source
> item was replaced during a copy or move, it identifies the affected
> item. Files already transferred stay in the destination. Check both
> folders and the operation result before trying again.
> See [Data safety](../ISSUES.md#data-safety).

| Task | What the model receives |
|---|---|
| [Select](#select-a-file-by-name), [find](#find-files), [copy](#select-and-copy-in-one-command) or [zip files](#create-a-zip-in-one-command) | Nothing when Copilot recognizes a local command. |
| [Ask a question](#ask-a-model-a-question) | Your message, language, active side, number of marked items and available actions. |
| [Analyze a folder](#analyze-folders-locally) | Nothing during local analysis. If you [send the list](#share-a-folder-list-with-a-model), the model receives your question, filenames and file properties. |
| [Read documents](#read-documents-and-check-sources) | Nothing while reading locally. With separate approval, the model receives your question and selected excerpts with filenames and source locations. |

With a model connected, an unrecognized command can reach the model as a
question. Choose **Offline** to prevent this. That setting leaves update
checks and file server connections unchanged.

## Try a copy without an account

1. Open two local test folders. Put two PNG files and one text file in
   the left folder. Leave the right folder empty.
2. Click the left panel and press **⌃⇧P**. Choose **Offline**. Click the
   gear icon to open **Copilot Settings** and leave **Direct mode** off.
   Drag the divider to the left of Copilot to adjust its width. In narrow
   file panels, the search field moves below the navigation controls.
3. Type `Copy all PNG files`. Look for **Local command**, a count of two
   matches and an arrow pointing right. Hover over each folder name to
   check its full path. Nothing has been copied yet.
4. Press **⌘↩** and choose **Cancel** in the copy dialog. The right folder
   should still be empty. Repeat the command and confirm the copy. Only
   the two PNG files should appear on the right. When you see
   **Copy started.**, check the status bar and the destination folder
   to confirm that the operation finishes.
5. Type the same command again, then switch panels. This invalidates the
   preview. The next command uses the new direction.

**Return** inserts a line break in the main input field. **Esc** returns
focus to the panels. From the input field, **Tab** or **⇧Tab** switches
to the opposite panel. **⌃⇧P** closes Copilot and clears the draft and
conversation.

## Select a file by name

Click the panel showing your local folder and type `Select chapter 6`.
If the only match is `Chapter_06.md`, review the preview and press
**⌘↩**. Copilot adds the file to your selection. It leaves `Chapter_60.md`
and a folder called `Chapter 6` alone.

- The same command can match `Chapter-006.txt`. You can also use
  `Select the editorial report` for `Editorial Report.md`. Capitalization,
  spaces, hyphens, underscores and leading zeros can differ. An exact
  filename including its extension takes priority.
- If `Chapter-006.pdf` also matches, choose one file from **Select File…**.
  This applies even in Direct mode. To mark several files, use a pattern
  such as `Select Chapter_*.md`.
- If `Select PDF` finds no matching filename, Copilot can interpret
  `PDF` as an extension. Use `Select all PDF files` to specify the
  extension explicitly.
- Copilot checks visible files in the current list. Check the filter
  and the active tab if a file is missing. A recognized selection
  command stays on your Mac even when there are no matches.

### Select local files while the other panel shows a network share

With a local folder active, type `Select all ZIP files` and press **⌘↩**.
Copilot marks the matching visible files and preserves your existing
marks. The other panel can show an SMB folder, even while it reloads.

**Select All**, **Clear Selection** and **Invert File Selection** also
apply only to the active panel. Close any search that includes subfolders
in that panel first. Check the selection again if you switch panels.
Copying, moving and creating ZIP archives with Copilot require two local
folders.

## All 28 local actions

Open the **…** menu in the Copilot toolbar to browse the actions. All
work without an account. The examples below assume Direct mode is off.

| Type this command | What happens when you confirm |
|---|---|
| `Select all PDF files` | Add matching files in the current list to the selection. |
| `Select all` | Mark all visible regular files and folders. |
| `Clear selection` | Remove all marks. |
| `Invert selection` | Toggle the marks on regular files. |
| `Copy selection` | Review the marked items and the destination in the opposite panel. |
| `Move selection` | Open the move confirmation dialog. Use test files for your first move. |
| `Create a folder named Invoices` | Review the proposed name `Invoices` in the active folder. |
| `Rename selected items` | Compare the current and proposed names of marked items. |
| `Compress selection as ZIP` | Choose an archive name and create the ZIP in the opposite folder. |
| `Show right folder on the left` | Open the folder from the right panel in the left panel. |
| `Show left folder on the right` | Open the folder from the left panel in the right panel. |
| `Compare folders` | Compare two unfiltered lists and replace the selection with the differences. |
| `Synchronize folders` | Review the direction and proposed changes in the synchronization dialog. Both lists must be unfiltered. |
| `Find file readme.md` | Find that exact filename in the active folder and its subfolders. |
| `Open quick filter` | Open an empty filter field for the current list. |
| `Show hidden files` | Show hidden items in both panels. |
| `Hide hidden files` | Hide them again in both panels. |
| `Sort by name` | Sort the active panel by the displayed name. |
| `Sort by size` | Sort by file size. |
| `Sort by date` | Sort by modification date. |
| `Sort by type` | Sort by the macOS **Kind** column. Different extensions can share the same kind. |
| `Refresh` | Reload the active panel. |
| `Enter folder Workshop` | Open the `Workshop` subfolder in the active tab. |
| `Up one level` | Open the parent folder. |
| `Go back` | Return to the previous folder in the tab's history. |
| `Go forward` | Move forward in the tab's history. |
| `Duplicate current tab` | Open the current folder in a new tab. |
| `Swap sides` | Exchange the two displayed folders. Other tabs and navigation histories stay on their original sides. |

Commands that copy, move, zip or rename **the selection** require explicit
marks. Moving the cursor to a file is insufficient. For
`Copy selection to the right`, activate the left panel first. Use two
local folders and finish any running search through subfolders. To
replace a completed search, confirm a new search in the same panel.

`Copy folder temp to Test` also works when the destination is active.
Exactly one panel must show the folder `Test`. The opposite list must
contain a single subfolder named `temp`. Copilot copies that folder and
its contents. A copy by file pattern uses the current filter and skips
subfolders. Both commands ignore unrelated marks. Copilot stops if the
source or destination is ambiguous, a link is involved or the selection
changes during validation. To choose another destination, use **F5** for
copy or **F6** for move.

## Change folders

Enter a folder name or local path. Check the destination in the preview
and press **⌘↩** to open it in the active tab. These commands work offline
with Direct mode on or off.

| Command | Destination |
|---|---|
| `Enter folder Workshop` | The `Workshop` subfolder. |
| `Leave this folder` | The parent folder, just like `cd ..`. |
| `Go to "Workshop/March 2026"` | A path relative to the current folder. |
| `Go to ~/Downloads` | The Downloads folder in your home directory. |
| `Go to /Applications` | An absolute local path. |
| `Go back` | The previous folder in the tab's history. |

Choose **… → Navigation → Open Folder** to open the one marked folder.
With no marks, Copilot uses the folder under the cursor. Use
**Up One Level** for the `..` entry. Quote names containing conjunctions,
as in `Go to "Research and Development"`. You can also type a path such
as `../Archive` directly or prefix it with `cd`.

Copilot checks these commands locally. Even if the destination is
missing, it keeps the command and folder list on your Mac. A model
cannot supply the destination path. Use two local panels with no
recursive search open. Files, symbolic links, packages and server
addresses are invalid destinations.

## Find files

Open two local folders, click the panel to search and press **⌃⇧P**.
Check the search term, folder and scope in the preview. Press **⌘↩** to
start the search. Results and the match count appear in the active panel.
These searches work offline.

During a longer search through subfolders, look below the search field
for the match count and elapsed time. When SudoCommander scans folders
it also shows the current path and how many entries it has checked.
Spotlight supplies matches only. Click **Stop Search** or press **Esc**
in the search panel to stop and keep the results so far. Press **Esc**
again to clear the search.

In the left folder, create five empty files named
`Plan.docx`, `Sample.docx.bak`, `README.md`, `Old-README.md` and
`README.md.bak`. Add an empty folder called `Archive.docx` and a second
folder containing `Quote.DOCX`. Activate the left panel and let each
search finish before starting the next.

1. `Find all DOCX files in this folder and its subfolders` finds
   `Plan.docx` and `Quote.DOCX`. It skips the folder `Archive.docx`
   and the backup `Sample.docx.bak`.
2. `Find file readme.md` finds only `README.md`. The search ignores case,
   but `Old-README.md` and `README.md.bak` are different names.
3. `Find all DOCX files in this folder only` finds just `Plan.docx`.

By default, searches include subfolders. Quote names containing spaces,
as in `Find "My Plan.pdf"`. For a dotfile, enable **Show Hidden Files**
and type `Find file .gitignore`. Search respects the panel's visibility
settings.

The search field shows the active filter. `name:readme.md` matches a full
name, `*.docx` matches an extension and `kind:file` excludes folders.
Edit the filter there or click **×** to clear it. **Find Files…** and
**Quick Filter** in the menu open an empty field for manual input.
Confirm a model's search suggestion separately. If the search term is
missing, Copilot asks for it.

## Select and copy in one command

Open the source folder in the active panel and the destination on the
other side. Type `Select all PDF files and copy them` and press **⌘↩**
once. This works offline.

With [Direct mode](#direct-mode) on, the copy starts immediately. With
it off, confirm in the copy dialog. You decide how to handle name
conflicts in either mode.

When the operation starts, Copilot marks the matching visible files and
copies only those files. Other marks stay in place. Filters still apply
and Copilot skips subfolders. `Copy all PDFs` copies the same matches
without changing any marks.

## Create a ZIP in one command

Open the source folder in the active panel and a different local folder
on the other side. Type `Zip all PNG files` and press **⌘↩** once.
`Pack all PNG files into a ZIP archive` also works offline.

Check the pattern, match count and destination in the preview. Copilot
packs the matching visible files into one ZIP. Filters still apply.
Subfolders, links and unrelated marked files stay out of the archive.
Use `Select all PDF files and zip them` to mark the matches as well.

With **Direct mode** on, several matches in a folder named `Photos`
produce `Photos.zip`. A single match named `Photo.png` produces
`Photo.png.zip`. If the name is taken, Copilot stops. With Direct mode
off, you can change the archive name or cancel before compression.

## Direct mode

Click the gear icon and turn on **Direct mode**. A lightning bolt and
the **Direct** label indicate that it is on. The setting persists for
your macOS user account across model changes and restarts. Turn it off
in the same place. It affects five actions.

1. **Copy** — Clear the draft, mark a file on the left and check the
   destination. **Copy Now →** starts the copy immediately. The arrow
   reverses when the right panel is active. You can also type
   `Copy marked files` and press **⌘↩** once. Name conflicts still
   require a decision.
2. **Move** — Review the direction and items. Confirming the preview
   starts the move without another dialog.
3. **New Folder…** — Choose this action from **…**, enter a single
   folder name that does not start with a dot and press **Return** in
   the name field.
4. **Select by Pattern** — Change the suggested pattern to `*.png`.
   Check the match count. Press **Return** to add the matches to the
   selection.
5. **Compress Selection as ZIP…** — Check the proposed name in the
   opposite folder before confirming. One file uses its name with
   `.zip` appended. Multiple items use the source folder's name.
   An existing archive blocks the operation. If the volume cannot
   safely create the archive, use the regular **Compress (ZIP) …**
   command.

Model suggestions always require confirmation. Switching Direct mode
on or off discards the current preview. Direct mode grants no permission
to share folder lists or document excerpts.

## Rename multiple items

Mark two test files and choose **… → Files and Folders → Rename Selected Items…**.
Add a prefix or suffix, replace an exact string, or select **Number in list
order**. Compare **Current Name** and **New Name** in the preview. File
extensions stay the same. Even with **Direct mode** on, the changes start
only when you click **Rename** in this dialog.

If two items would get the same name or a name is already in use, Copilot
blocks the rename. This can also happen when only the capitalization
changes. If you cancel or an error occurs, some items may keep their new
names. There is no automatic undo. Check the list afterward.

**On exFAT**, a newly created file can return different identifiers on
successive checks. If Copilot cannot reliably identify a file, it skips
that file during folder analysis. The rename preview may also be
unavailable. Check that the list includes every file you expect.

For batch renames, multistep plans and report exports, Copilot checks the
destination volume before making any changes. If the volume cannot reliably
prevent a rename from overwriting an existing file, Copilot stops. Save the
report to an APFS folder, or copy your files to one and rename the copies
there.

## Analyze folders locally

1. Open two separate local test folders. In the left folder, put two PDFs,
   one `.jpg` image and a subfolder containing another PDF. Make sure the
   names `PDF` and `JPG` are still available in the left folder.
2. Click the left panel and open Copilot with **⌃⇧P**. Choose
   **… → Analyze Folder…** or type `Analyze the folder` and press **⌘↩**.
   This example uses **Ask Every Time**, the default under
   **Copilot Settings → Folder Analysis**.
3. Choose **Active Panel** and leave **Include subfolders** off. Click
   **Review List** to scan the top level on your Mac. The PDF in the
   subfolder should be absent. Click **Summarize** to see counts, sizes,
   file types and examples. If you scan both panels, each gets its own
   summary.
4. Choose **Change Scope…** to explore the other options. **Marked Items**
   uses your marks. **One Folder** uses a single marked folder or, if
   nothing is marked, the folder under the cursor. **Both Panels** scans
   two different open folders. **Active Panel** and **Both Panels** include
   items hidden by a quick filter. Check the scope before scanning.

The list can contain up to 250 entries and 24,000 characters in total.
Copilot inspects at most 4,096 entries per panel. Check the notices for
skipped items and partial lists. Copilot skips hidden files, packages,
links, common key files and items it can identify as offline or specially
protected.

Folder analysis reads names and metadata only. For example, it cannot
tell whether a PDF is password-protected. Even ordinary filenames can
reveal private information.

## Review changes before applying them

With the left panel active, return to **Active Panel**, leave **Include
subfolders** off and click **Review List**. Choose **Plan Folders by File
Type…**. In the example above, the preview shows full paths for two new
folders and three moves. The PDF in the subfolder stays where it is. Click
**Cancel** on your first try and check both panels. Then recreate the plan.

Copilot groups only files at the top level of the source folder by
extension. Each type takes two steps, one to create a folder and one to
move the files. If you have more than 12 types, narrow the list with
**Marked Items**. An existing destination folder blocks the plan.

To apply the plan, review every row, check **I approve these changes once.**
and click **Run Plan**. This approval is required even in **Direct mode**.

A plan can include up to 24 steps and 250 changes in total, including new
folders. It can create immediate subfolders, copy files, move files within
a volume or rename files in place while preserving their extensions.
Each source file can appear only once. Plans cannot overwrite files,
delete items or move entire folders. For a plan involving both panels,
the folders must be separate, with neither inside the other.

If the list changes or Copilot finds a conflict before starting, generate
a fresh preview. If you cancel or an error occurs during execution,
completed changes stay in place. The report groups changes under
**Completed**, **Pending** and **Uncertain**. Check any uncertain paths
in the file manager before trying again.

## Ask a model a question

Click the gear icon to open **Copilot Settings** and choose a **Provider**.
Copilot remembers your choice. Check who will receive your question
before sending it.

- **ChatGPT** uses your ChatGPT plan. Choose **Continue with ChatGPT**.
  In your default browser, check the account, workspace and permissions
  before granting access. Back in Copilot, acknowledge the usage notice
  and choose an available model. Use the account menu to add or switch
  accounts.
- **API key** uses separate billing. Check the HTTPS base URL. It should
  end just before `/chat/completions`. The service operator also receives
  your key. Enter it only in the secure field and click **Save Connection**.
- **Local model** requires a compatible service running on your Mac, for
  example at `http://127.0.0.1:1234/v1`. A key is optional. Check whether
  the service stores or forwards data, then click **Save Connection**.

Click the circular arrow to refresh the model list. For an API or local
service, you can also enter a **Model ID**. Copilot saves an ID you type
after the first successful request. The service must return the expected
structured response. Copilot never switches services automatically.

### Load a ChatGPT account

When you reopen Copilot with **ChatGPT** as the saved provider, you can
use local commands without loading the account from Keychain. If the button
below your question says **Load ChatGPT Account**, pressing **⌘↩** loads
only the account. Your draft stays in place. Check the account and model,
then send the question separately.

Switching from another provider to ChatGPT loads the account immediately.
For an API or local service, Copilot may read a saved key as soon as you
reopen it. Checking or renewing a session may also trigger a Keychain
prompt. Enter your Keychain password only in a trusted macOS dialog.
Signing in or switching accounts may clear your draft.

### Send a question

Try asking `Which key opens the copy dialog in SudoCommander?` For an
ordinary question, Copilot sends what you type. It does not automatically
attach filenames, paths, file contents or earlier messages. Canceling
cannot recall information already sent.

Model suggestions require separate confirmation. Review the local preview
to see exactly what Copilot will do, then verify the result in the file
manager. The conversation holds up to 20 messages.

### Sign out and remove keys

Your Mac stores ChatGPT credentials and API keys in the local Keychain.
Closing Copilot or choosing **Offline** leaves them in place.

- In **Copilot Settings**, select the ChatGPT account and click **Sign Out**.
  Check the result. The account name may still appear after you sign out
  locally. The account stays registered and other accounts are unaffected.
  If Copilot cannot confirm that the service revoked access, check your
  ChatGPT settings.
- For an API or local service, **Remove Key** applies to the selected
  provider and base URL. To select a previous address, enter it again,
  leave the key field blank and click **Save Connection**. Leaving the
  field blank does not delete a saved key. The key stays valid at the
  provider until you revoke it there.

## Share a folder list with a model

Open **Analyze Folder…**. To try both panels, enter
`Create a folder called Course Materials on the right and copy all PDFs into it.`
Choose **Both Panels**. Check the list, your question and the displayed
recipient.

**Send List Once** shares your question, relative names, item IDs, panel
sides, types, sizes, modification times, scope and omission counts.
Copilot does not attach file contents or the absolute paths shown in the
preview. The model may reply with an explanation, a follow-up question
or a plan. All proposed changes require local checks and your one-time
approval.

Under **Copilot Settings → Folder Analysis**, choose **Active Panel** or
**Both Panels** as the default to skip the initial scope question.
**Skip list review for typed folder requests** is off by default. If you
turn it on, clicking **Send List** or pressing **⌘↩** for a recognized
folder question sends the top-level list immediately. It can include
names hidden by a quick filter. Typing alone sends nothing.

The orange notice shows the scope and recipient. Permission also applies
to **folders you open later** with the same scope, connection and model.
To revoke it, turn the option off or choose **Ask Every Time**. Opening
**Analyze Folder…** from the toolbar or responding to a model's request
for a list always takes you through list review.

If you start with an ordinary question, the model may already have
received your text when it asks for a list. For confidential names, start
with **Analyze Folder…**. Review the names even when using a local service.


## Read documents and check sources

For a first test, create two text files with fictional course descriptions.
Add a line that says “Internal note” to one of them. You can then check
whether removing that line from the preview keeps it out of the text
sent to the model.

You can complete steps 1–4 **offline**. If you want a report, [connect to
a provider](#ask-a-model-a-question) and choose a model that supports
structured responses before opening the document analysis window.

1. Press **⌃⇧P** to open Copilot. Click the document with a magnifying
   glass or choose **Analyze Documents…** from the **…** menu. If you're
   already reviewing a folder list, **Read Documents…** opens the same
   file selection. In that case, skip to step 3.
2. Choose the scope. Leave **Include subfolders** off for now. Click
   **Show File List** to check filenames and file properties. The
   [folder analysis limits](#analyze-folders-locally) apply.
3. Uncheck any files you want to exclude. If more than 16 files match,
   choose the files yourself or click **Select First 16**. For scanned
   PDF pages, you can turn on local text recognition (OCR). Copilot
   starts reading file contents when you click **Read Selection Locally**.
4. Choose an excerpt on the left. On the right, select “Internal note”
   and press Delete. The original file stays unchanged. **Restore Original**
   resets the excerpt. Uncheck it on the left to exclude it entirely.
   Review filenames and source locations too, including worksheet names.
   Use the file numbers in the list to tell files with the same name apart.
5. Check the recipient and your question. Try “Summarize each course
   separately. Identify the intended audience, learning objectives and
   prerequisites. What information is missing from the descriptions?”
6. Check **Approve once** and click **Send Excerpts and Question**.
   Copilot sends your question and each checked excerpt's number, filename,
   location and displayed text. Changing the question, excerpts, selection
   or model cancels your approval. Neither [Direct mode](#direct-mode) nor
   [permission to share folder lists](#share-a-folder-list-with-a-model)
   covers excerpts. Canceling cannot recall text already sent. The provider
   may retain data even with `store=false`.
7. Click **Source 1** or another citation in the result. The right side
   shows the exact text sent. Check that the note you removed is missing.
   SudoCommander checks the source numbers and requires the first report
   to cite every submitted document at least once. Read each cited excerpt
   to judge whether it supports the claim.

### Ask follow-up questions and save reports

**Ask a Follow-Up…** reopens the excerpts sent for that result, including
your edits. Review them again. A follow-up can focus on specific documents.
Try “Which courses require prior knowledge of Excel?” Copilot leaves earlier
questions and answers out of the request. Use **Your question** to switch
between results. When you close the analysis window, the summary and
citations stay in the temporary conversation until you close Copilot.

Choose **Save Report…** to export a Word, Excel or Markdown file. Pick a
local folder and a filename that is still available. The report includes
your question, the findings and source locations. It omits the excerpts,
but the answer itself may repeat confidential information. Excel reports
have separate worksheets for findings and sources.

If you plan to ask follow-up questions or reorganize files, save the report
outside both open folders. A change to either list may require a new
analysis. You can still save the finished report in other formats.

**Plan Rename…** uses the title when Copilot can match it to a single
file and keeps the file extension. **Plan Sorting…** suggests new folders
by topic on each side. Both actions open a separate
[preview of the changes](#review-changes-before-applying-them). Check each
file and destination path. Files change only when you approve and run
the plan.

### What the preview can read

- **PDF** shows text by page, with optional local OCR for scanned pages.
  Copilot checks up to 200 pages and attempts OCR on up to 30 pages per
  PDF. It skips pages with annotations that could cover content. A PDF's
  text layer can contain invisible text. Never rely on a visual cover
  alone to protect confidential information.
- **Word (.docx)** includes paragraphs, headings and table rows. The
  source location for a heading gives its paragraph number.
- **Excel (.xlsx)** includes worksheet names, cell addresses and saved
  values. Copilot does not recalculate formulas. Results may be out of
  date, and dates and numbers may appear as raw values.
- **PowerPoint (.pptx)** includes slide text and speaker notes.
- **Text (.txt, .csv, .md, .markdown)** shows line ranges. Use UTF-8 or
  UTF-16 with a byte order mark. Copilot checks the first 100,000 characters.

Copilot cannot read password-protected documents, legacy binary Office
files, macro-enabled formats or text in images embedded in Office files.
It skips hidden elements it detects. Some content may be missing, and some
hidden text may still be readable. Check **Notices** before approving
the request.

You can read up to 16 files at a time, each up to 32 MiB. The preview
offers up to 180 excerpts and 90,000 characters of text per file. Each
request can include up to 120 excerpts and 60,000 characters, including
filenames and source locations. Copilot counts UTF-16 code units, so some
characters count twice. **Limit Selection** takes one checked excerpt from
each file in turn until it reaches the limits. Review the resulting
selection before sending.

## Troubleshooting

- **The panels changed.** Check the active panel, marked items and
  direction. Wait for both folders to finish loading. Edit your request
  or choose the action again.
- **Open two local folders and finish any recursive search first.** Click
  **×** to close the search and open two local folders. For a command
  that only marks files, just the active panel needs a local folder.
- **The reply was incomplete or invalid.** Copilot prepared no action.
  Check that the selected model supports structured responses. For file
  operations, you can also choose a [local action](#all-28-local-actions).
- **An operation started, but the result is unclear.** Check the status
  bar, source and destination before trying again. Completed changes may
  still be in place. Avoid editing the same files in other apps while the
  operation is running.
