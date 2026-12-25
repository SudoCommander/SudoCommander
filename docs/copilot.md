# Copilot in SudoCommander

**SudoCommander 0.10.4 beta** · Apple Silicon · macOS 14 or later

Press **⌃⇧P** (Control-Shift-P) or click the sparkles icon to open Copilot
to the right of both file panels. You can type commands in English or
German regardless of the interface language.

Copilot starts **Offline**. You can [try a file command](#try-a-copy-without-an-account)
without signing in. Check the button below the input field before you press
**⌘↩** (Command-Return). Its label tells you what will happen.

[All 32 local actions](#all-32-local-actions) · [Change folders](#change-folders) ·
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
| [Ask a question](#ask-a-model-a-question) | Your message and language. For ordinary questions with two ready local panels, Copilot can include up to three recent exchanges with the same model, the active side, number of marked items and available actions. |
| [Analyze a folder](#analyze-folders-locally) | Nothing during local analysis. If you [send the list](#share-a-folder-list-with-a-model), the model receives your question, filenames and file properties. |
| [Read documents](#read-documents-and-check-sources) | Nothing while reading locally. With separate approval, the model receives your question and selected excerpts with filenames and source locations. |

When the button says **Send to ChatGPT**, pressing **⌘↩** sends your
question with the context shown below the input. A local command that fails stays on your Mac until you explicitly
send it. Choose **Offline** to keep all questions local. That setting
leaves update checks and file server connections unchanged.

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

## All 32 local actions

Open the **…** menu in the Copilot toolbar to browse the actions. All
work without an account. The examples below assume Direct mode is off.
While you have a draft, actions that would replace it are unavailable.
Finish the request or empty the input field to use them. For **Copy**
and **Move**, place the blue cursor on a file. Orange marks take priority.
**Tab** switches panels from the lists or the Copilot input. It preserves
your draft and cancels approval for the old panel selection.

| Type this command | What happens when you confirm |
|---|---|
| `Select all PDF files` | Add matching files in the current list to the selection. |
| `Select all` | Mark all visible regular files and folders. |
| `Clear selection` | Remove all marks. |
| `Invert selection` | Toggle the marks on regular files. |
| `View the file` | Show the current file using the built-in viewer or Quick Look. |
| `Edit the file` | Open text in the editor. Use **F4** to open other types in their default apps. |
| `Rename the file to Notes.txt` | Review the current file and its proposed name in the same folder. |
| `Switch panels` | Activate the opposite panel. |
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

To copy one file, place the blue cursor on it and click **Copy** or type
`Please copy the file` or `Bitte kopiere die Datei`. You can leave the
file unmarked. With a single orange mark, Copilot copies the marked file.
If several items are marked, the single-file command asks you to choose
one. Use **Copy** or `Copy` to copy all marks together.

### Copy under a new name

With `Test.zip` on the left and another folder on the right, type
`Copy Test.zip to the right and rename the copy to HTML.zip` or
`Kopiere die Datei Test.zip in den rechten Panel Bereich und benenne sie in HTML.zip um`.
Check both names and the arrow, then choose **Copy** or **Copy Now**.
The original stays on the left. The copy appears as `HTML.zip` on the
right. No intermediate `Test.zip` or folder review is required. This
preview is the approval even with Direct mode off. A conflict at an
explicit target stops the operation.

You can also use `Copy the file as HTML.zip` or `Move the file as HTML.zip`.
A move retains the extra confirmation when Direct mode is off. A name
without an extension inherits the original extension, so `Benenne die
Datei in xyz um` proposes `xyz.zip` for a ZIP. Use **F2** for an extension
change. Put names that contain words like “and” in quotation marks.

After copying, try `Rename the copy to Web.zip`. After creating a ZIP,
try `Benenne das Archiv in Auswahl.zip um`. Copilot can use the latest
successful single result even on the opposite side. Check the side
and the name before confirming. Replacing the result, navigating away
or clearing the conversation invalidates that reference.

Commands that explicitly refer to **the selection** require marks. For
`Copy selection to the right`, activate the left panel first. Use two
local folders and finish any running search through subfolders. To
replace a completed search, confirm a new search in the same panel.

To copy one folder by name, open the destination in the other panel.
Activate the panel that contains the folder and type `Copy folder Test 4`
or `Bitte kopiere den Ordner Test 4`. Check the source and destination,
then press **⌘↩**. Copilot copies the visible folder and its contents.
You can leave the cursor on another row. The name must match a single
folder, ignoring case. `Test 40` is a different name. You can also specify
a direction, as in `Copy Test 4 to the right`, `Kopiere Test 4 nach rechts`
or `Kannst du bitte den Ordner Test 4 nach rechts kopieren?`. To specify
both panels, use `Copy folder Test 4 from left to right` or `Kopiere den
Ordner Test 4 von links nach rechts`. Check the arrow and the paths in the
preview. The explicit source can be the inactive panel.

For `Copy the folder from left to right`, activate the left panel and
mark a single folder. `Kopiere den Ordner von links auf die andere Seite`
works the same way. To copy a literal folder name containing a direction,
put the name in quotes.

For `Copy the folder`, a blue row shows the cursor. Orange shows a mark.
If Copilot offers **Mark and Review Copy**, check the name and click
the button or press **⌘↩**. Copilot marks that row and opens a preview.
You still confirm the copy separately, even in Direct mode. You can also
click in the file panel and press **Space** to mark a folder yourself.

If you would like model advice first, **Send to ChatGPT** below the
local action sends only your original text. After a request to mark an
item, reply `Marked` or `ist markiert`. Copilot checks the marks in the
original panels. If you marked a file or several folders for a single
folder copy, use **Choose Folder…** or **⌘↩** and select one folder for
review. Your other marks stay in place. Changing panels or folders
discards the pending request. If you change the marks while answering
the question, check the fresh preview before confirming.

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

Try `Find summary`, `summary suchen` or `Find files containing summary`. Copilot suggests
**Part of name**, which finds both `Meeting-Summary.md` and
`summary_2026.txt`. It ignores case and looks for the letters in order
as one continuous phrase. It does not correct spelling. To look inside
files instead, choose **File contents**. To match only the complete
filename, choose **Exact name** or type `Find file summary`.
Check the folder and click **Start Search**. Choosing an option alone
never starts a search, even in Direct mode.

For a phrase, try `Find files with Meeting Summary` or `Find "Meeting Summary"`.
Both suggest a partial name and can find `Meeting Summary.md`. A space
matches a space. To match only the name without an extension, type
`Find file "Meeting Summary"`. Switching panels updates the preview for
typed searches, including exact names and extensions. Check the new
folder before starting.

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

## Create a ZIP from search results

Open a local folder on each side. In Copilot, enter `Find all HTML files
and create a ZIP file`. Choose **Find Files for ZIP** or press **⌘↩**.
Copilot finds files ending in `.html`, including `.HTML`, in the active
folder and its subfolders. The reply shows the number of files, the
destination on the other side and an available archive name.
For a name fragment, try `Find files containing index and zip them`. This
includes matching files in subfolders. Add `in this folder only` before
`and zip them` to stay in the current folder.

- **Show Matches** lists the files with their relative paths.
- **Create ZIP** packs those files in one click. The archive keeps their
  relative folders, so `index.html` and `Chapter/index.html` stay separate.
  The reply shows the archive name when compression finishes.
- If the name becomes unavailable, review the new name before continuing.
  Existing files stay intact. Compression temporarily needs local space
  for a copy of the matching files.

You can also start a search first, ask `How many results?` and then type
`Zip these files`. Copilot uses the marked matches if you marked any,
otherwise it uses all matching files. `Zip the results` means all matches.
`Zip the selected files` requires a selection. Check the count and choose
**Create ZIP**. These follow-ups work offline. The search results stay on
your Mac. Switching panels or changing folders, clearing the conversation
or starting another search retires the previous result action. For an
incomplete search, run it again or narrow the query before archiving.

## Create a ZIP from the current list

Open the source folder in the active panel and a different local folder
on the other side. Type `Zip all PNG files` and press **⌘↩** once.
`Pack all PNG files into a ZIP archive` also works offline.

Check the pattern, match count and destination in the preview. Copilot
packs the matching visible files into one ZIP. Filters still apply.
Subfolders, links and unrelated marked files stay out of the archive.
Use `Select all PDF files and zip them` or `Select all HTML files and
then create a ZIP file from them` to mark the matches as well.

`Find Kanban and create a ZIP file` includes visible files whose names
contain `Kanban`, including `Kanban.html`, `Kanban03.html` and
`Kanban Copy.html`. It keeps the current filter and marks. To match
only the full name, use `Find Kanban.html and create a ZIP`. For an
exact name without an extension, use `Find file Kanban and create a ZIP`.
These filename commands search the current list only.

Outside a search, use `Zip the files` for a selection. Only marked items
go into the archive. If nothing is marked, Copilot asks you to mark
items first. Moving the cursor alone does not select a file. If you ask
to find files and also specify an existing selection in the same command,
Copilot asks which set you want to zip.

With **Direct mode** on, several matches in a folder named `Photos`
produce `Photos.zip`. A single match named `Photo.png` produces
`Photo.png.zip`. If the name is taken, Copilot stops. With Direct mode
off, you can change the archive name or cancel before compression.

## Direct mode

Click the gear icon and turn on **Direct mode**. A lightning bolt and
the **Direct** label indicate that it is on. The setting persists for
your macOS user account across model changes and restarts. Turn it off
in the same place. It affects five actions.

1. **Copy** — Clear the draft, place the cursor on a file on the left
   or mark several items with **Space** and check the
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

## Use a suggested filename

1. Place the cursor on a local file or mark it. Ask for a single name,
   for example `What would you name Test.zip if it contains selected HTML files?`
   If you named the file in your question and it is visible in the
   opposite panel, you can select it there after the reply.
2. Check both names under the answer, for example
   `Test.zip → Selected-HTML-Files.zip`. Click **Rename** to apply that
   name in the same folder. This works with Direct mode on or off.
3. You can also type `Then rename the selected file` or
   `Dann benenne die markierte Datei um`. Check the preview and click
   **Rename** or press **⌘↩**. This follow-up stays on your Mac.

Copilot uses a single clear name from the latest ordinary answer. It
checks the selected file, its extension and the availability of the name
locally. It sends no folder list. If the answer offers several names,
ask for just one. Changing the file or opening another folder invalidates
the preview. For a different extension, use **F2**.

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

For renames, multistep plans and report exports, Copilot checks the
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

If you selected **ChatGPT**, opening Copilot restores your saved account
and cached models from the macOS Keychain and local settings. Opening the
sidebar sends no question and starts no sign-in. Choose **Offline** before
closing Copilot if you prefer to skip this step next time.

If you cancel or deny access, local commands still work. Click **Load
ChatGPT Account** to retry. Check the account and model, then send your
question separately. Copilot keeps your draft while loading the account.

For an API or local service, Copilot may read a saved key as soon as you
reopen it. Checking or renewing a session may also trigger a Keychain
prompt. Enter your Keychain password only in a trusted macOS dialog.
Signing in or switching accounts may clear your draft.

### Send a question

Try asking `Which key opens the copy dialog in SudoCommander?` For a
follow-up, type your answer in the same conversation. With two ready
local panels, an ordinary question can include the last three plain
questions and answers exchanged with this model. Choose **Clear** to
start fresh. Closing Copilot, changing the account, model or panels,
or running a local command also resets this context.

Copilot keeps this short history in memory. It excludes local commands,
file lists, document excerpts and action proposals. Any names or paths
you type into a question yourself can be included. Canceling a request
cannot recall information already sent.

If Copilot cannot turn your request into a local action, look below
the input field. With ChatGPT connected, click **Send to ChatGPT** or
press **⌘↩**. The button shows which model service will get your request.
For a file operation, the model can refer to the current file, an exact
name in your question, a count of marked files or the last result.
Copilot resolves the reference on this Mac and shows the affected files.
You can [run a suggestion](#use-a-suggestion) with one click. If a
detail is missing, the model can ask a follow-up question.

If a local command is unavailable or the panels have changed, Copilot
can send just your text. Include only information you intend to share.
The model can suggest a search or give a text reply. For example, it
might offer **Start Search** to find PDF files. Check the proposed scope
before clicking. If the reply asks for a detail, you can edit the
original request in the field. A text-only request includes no earlier
messages. For an outstanding copy request you can [mark the items and
reply directly](#all-32-local-actions).

Typing, switching folders and failed local actions never send the draft.
When the button changes from a local action to **Send to ChatGPT**, it
pauses briefly to prevent a double press from sending the text. If you
see **Load ChatGPT Account**, load the account first. Your text stays
in the field until you send it.

If a model request fails, use **Retry Question** or **⌘↩** to ask again
with the current panels. After you cancel a question or Copilot discards
a suggestion for an earlier panel, click **Retry Question** explicitly.
The retry can include recent exchanges, the current side, selection
count and available actions. If a text-only request fails or you cancel it, the draft stays
in the input field. You can edit it or send it again.

You can ask ordinary questions while a panel is loading or displaying
search results. If the local panels cannot be verified, Copilot requests
a text reply. A panel change invalidates pending file actions while a
text answer can still arrive.

### Use a suggestion

A suggestion shows the action you can take. For example, click **Start
Search** on a reply offering `Find files containing summary` to search
immediately. A supported action such as **Sort by Size** runs when you
click it. Moves, name prompts and conflicts keep their usual checks.
Receiving a reply alone never runs a command. The action buttons leave
unsent text intact and never send a second question to the model.

Choose **Review Suggestion** to check or edit a search first. You can
switch between **Part of name**, **File contents** and **Exact name**.
A search from an earlier reply opens a fresh preview for the current panel.

Other action suggestions apply only to the original panels and selection.
Changing them or starting a new command retires the offer. An unambiguous
action may already have its preview open. Review it before confirming.
If Copilot cannot recognize a suggested command, it keeps the explanation
as text. For search terms with several words, try quotation marks as in
`Find files containing “terms and conditions”`. The conversation holds up
to 20 messages.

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
2. Choose the scope. Leave **Include subfolders** off for now. With a
   model connected, you can enter your question here or keep the suggested
   summary with citations. You can edit it again before sending. Click
   **Show File List** to check filenames and file properties. The
   [folder analysis limits](#analyze-folders-locally) apply.
3. Uncheck any files you want to exclude. If more than 16 files match,
   choose the files yourself or click **Select First 16**. For scanned
   PDF pages, you can turn on local text recognition (OCR). Copilot
   starts reading file contents when you click **Preview Text Locally**.
   If the preview is empty, check the reason beside each filename.
   **Try Local OCR** appears when Copilot skipped pages without text
   because text recognition was off. The retry stops at the preview.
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

If a panel reloads before you read the files, Copilot checks the scope and
file list again. It keeps your selection when the checks match. If files
or panels change, save any reports you need under **Results**
before clicking **Refresh Document Scope**. Check the folders and show
the file list again. Your question stays in place. Copilot clears the
previous selection, excerpts, approval and reports from the dialog.
After replacing an existing list or choosing **Change Scope…**, check
the files you want to read again.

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
  OCR can also help when a page contains only spaces, replacement
  characters or invisible formatting characters in its text layer.
  If some pages yield text and others do not, check the warning above
  the excerpts. **Back to Files** clears your edits and offers **Try
  Local OCR**. Review the new preview before sharing any excerpts.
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
  operations, you can also choose a [local action](#all-32-local-actions).
- **An operation started, but the result is unclear.** Check the status
  bar, source and destination before trying again. Completed changes may
  still be in place. Avoid editing the same files in other apps while the
  operation is running.
