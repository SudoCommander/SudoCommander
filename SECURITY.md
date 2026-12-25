# Security Policy

## Reporting a vulnerability

Please keep vulnerabilities out of public issues, discussions and pull
requests. Use **[Report a vulnerability](https://github.com/SudoCommander/SudoCommander/security/advisories/new)**
on the repository's **Security** tab when private reporting is available.
If you cannot access the form, ask the person who gave you the app
for a confidential contact before sharing details.

Include the displayed app version, macOS version, steps to reproduce and
possible impact. Use synthetic files. Omit credentials, browser sign-in
links, personal paths and document contents. Check screenshots for account
labels, tab names and both panes. We aim to reply within a week and
agree on a disclosure date for confirmed issues.

## Supported versions

Security fixes target the current beta line. Check the [release notes](https://github.com/SudoCommander/SudoCommander/releases)
for the latest published version.

## Security properties of this app

SudoCommander runs with your macOS user permissions, outside the App
Sandbox ([ADR 0001](docs/adr/0001-no-app-sandbox.md)). It does not request
root access or use `setuid`. macOS privacy controls still apply. Only grant
access you need for the task.

**File server credentials.** SSH/SFTP uses the system OpenSSH client
and your `~/.ssh/config` in batch mode. Use a regular account. Verify a
new host's fingerprint independently and set up noninteractive access
before connecting. macOS handles SMB authentication in its own dialog.

The Connect dialog remembers the last address. Never include a password.
The parser strips recognizable passwords from addresses and rejects
ambiguous forms. For a path containing `@`, use an explicit address
such as `sftp://host/path@name` or `sftp://user@host:2222/path@name`.
Without a user, you can also spell an at-sign as `%40` in an explicit
SFTP URL. The path editor does so automatically when showing an existing
connection. Previously remembered ambiguous entries are cleared when the
dialog opens.

## Copilot and privacy

Copilot is optional. It starts **Offline** and remembers the provider you
choose. The file manager and local commands, including selection by name,
work without a model. For example, `Select chapter 6` can match
`Chapter-006.txt` in the active local pane. A recognized selection command
stays local even when no file matches. Several matches require you to
choose a file.

**Check the button before pressing ⌘↩.** A phrase outside the local command
set may become a model question. Use **Offline** when you want to rule
out sending a model request. This setting leaves the separate update
check and file server connections unchanged.

### Accounts and keys

- **ChatGPT.** Reopening the sidebar with ChatGPT selected restores the
  saved account and cached models from Keychain and local settings.
  Opening the sidebar sends no question and starts no sign-in. Choose
  **Offline** before closing it to skip account loading next time.
  If you deny access, local commands still work. **Load ChatGPT Account**
  retries the read. Sending a draft takes a separate action. Signing in
  or switching accounts can clear a draft.
- **API key.** Choose a trusted HTTPS base URL. Each saved key belongs to
  one provider and base URL. Treat a custom endpoint as a recipient of
  both the key and any requests.
- **Local model.** Supply an OpenAI-compatible service on this Mac.
  The address must use HTTP or HTTPS on loopback. A key is optional.
  The service can log or forward requests. Selecting an API or local model
  connection or reopening it can read its saved key.

Copilot stores ChatGPT registrations and sessions and API keys in the
local macOS Keychain with synchronization disabled. It checks credentials
before sending and rechecks the connection before using a successful
reply. A macOS Keychain prompt can recur when loading, checking or
renewing access. Enter a Keychain password only in a trusted macOS
dialog. Enter API keys only in the dedicated secure field.

App preferences can retain the provider, base URL, model choices,
ChatGPT model catalog, Direct mode, folder scope and list-sharing
permission. Keep secrets out of the address, model name and prompts.
Closing Copilot clears the draft and conversation. To sign out or
remove keys, follow [Remove saved connections](INSTALLATION.md#remove-saved-connections).
Signing out of one account leaves its registration and any other
accounts in place.

### What the selected service receives

Each request identifies the chosen model and can include credentials,
language and instructions for the response. The table shows what
SudoCommander adds from your workspace.

| Action | Data sent |
|---|---|
| Recognized local command, local folder summary or local document preview | No model request. |
| Ordinary question | Your text and language. With two verified local panels, the active side, mark count, available actions and up to three recent plain exchanges with the same model can be included. Earlier messages may contain names you typed. Copilot keeps cursor details, file listings and local operation results on your Mac. |
| Ask Model for advice on a local command | Your text and language. No panel information. A reply can offer search text for review. It cannot perform an action or request a folder list. |
| Send a folder list | Your question, relative names, numeric IDs, sides, types, sizes, modification times, scope, recursion and omission details. The list excludes absolute roots and file contents. |
| Send document excerpts | Your question and checked passages, including their numbers, filenames, locations and reviewed text. A follow-up sends the newly approved set. Earlier questions and replies are omitted. |

**Anything in your text can leave this Mac.** Names, worksheet labels,
notes and excerpts can also disclose private data. Check the recipient
and remove sensitive material first. Cancellation cannot recall data
already delivered. Document requests set `store=false`. A provider
may still retain data under its own policies.

**Suggestions.** You can review a search before running it. Quoted
searches in a text reply must use a term from your question. A single
filename in a reply can also become a local rename offer. Check both
names before clicking. Other file actions require a structured response.
SudoCommander resolves the file and destination on your Mac and checks
the panel state again. A model suggestion always needs a separate click,
even in Direct mode.

**Folder lists.** By default, review the list and choose **Send List Once**.
A whole-folder scan can include names hidden by a pane's quick filter.
The scanner skips recognized sensitive names, hidden entries, packages,
links and recognizably offline or protected items. It cannot recognize
all sensitive data or check encryption inside documents.

With a fixed scope you may enable **Skip list review for typed folder
requests**. A typed folder request can then send a nonrecursive list as
soon as you click **Send List** or press **⌘↩**. This permission covers
future folders for the same scope, connection, credential revision and
model. To revoke it, set **Default Scope** to **Ask Every Time** under
**Copilot Settings → Folder Analysis**. **Analyze Folder…** and a model's
request for more context always lead to review.

**Documents.** The file list checks metadata. **Preview Text Locally**
reads selected files and can perform local OCR on PDF pages. **Try Local
OCR** repeats the local read with text recognition. Visible redactions,
hidden styles and number formatting may conceal readable text or raw
values. Review the excerpts and sources. Every submission needs fresh
approval and **Send Excerpts and Question**, even with Direct mode or a
list permission enabled. A citation establishes that a passage was sent.
Check the claim against the original.

After the document window closes, the sidebar can still contain the
question, summary and references. Exported reports persist on disk.
Their answers can reproduce sensitive text even without an excerpt
appendix. Use a private local folder for reports.

### What can change files

**Direct mode** starts off and persists across providers. When enabled,
**Copy Now** copies the marked items in the displayed direction.
Without marks it uses the regular file under the blue cursor.
Submitting a recognized local copy or ZIP command can start work
immediately. A move starts when you approve its preview, without a second
dialog. Copy conflicts still require a decision. A direct ZIP stops at a name conflict.
Folder creation and pattern selection can use inline fields. Bulk rename
and synchronization have separate dialogs.

For a single rename or a copy with a new name, submitting the displayed
preview authorizes the operation in either mode. A typed destination must
be a single visible filename and preserve the extension. An occupied name
blocks the operation. File references such as “the copy” are resolved
against the last local result. Check both the side and filename.

A model can return misleading text. A suggestion must pass local checks
and requires your confirmation, even in Direct mode. Model replies cannot
supply arbitrary paths, run shell commands or enable Direct mode. Review
each plan's sources and destinations. Execution needs a separate one-time
approval. List sharing and document approval cannot authorize a write.

A plan can create subfolders, copy or move files, or rename them. The
model can reference listed files by ID and suggest restricted single
names. The app rejects occupied destinations. Other programs can replace
files between a check and a write, including during report export. Avoid
simultaneous writers. If an operation fails, is cancelled or has an
uncertain result, check both locations before retrying. Completed changes
can remain. The [Copilot guide](docs/copilot.md) explains how to review
what you share and approve changes to your files.

## Network connections

SudoCommander has no analytics service. The following actions can
generate network traffic.

- **Update check.** By default, each launch contacts the GitHub Releases
  API. The `User-Agent` contains the app name and version. The app supplies
  no account or installation identifier for this check. The download
  button opens an HTTPS link on `github.com` or a subdomain in your browser.
- **Feedback.** In **Help → Report a Bug**, choosing **Open GitHub Form**
  includes the displayed app version and macOS version in the URL your
  browser opens. The app adds no filenames, paths or logs. Review the
  issue before you submit it. **Copy Template** puts the template on
  your clipboard without opening GitHub.
- **File servers.** SSH/SFTP uses the server you select. A saved server
  pane can reconnect on launch. Server panes refresh when the app
  becomes active. With connection sharing enabled, OpenSSH can keep
  the connection open for up to 120 seconds after the last command,
  including after quit. macOS handles SMB mounting and authentication.
- **Copilot.** ChatGPT authorization, account verification, token renewal,
  revocation, model lists and requests use `auth.openai.com` and
  `api.openai.com`. Sign-in opens the default browser and briefly listens
  for a callback on a system-assigned port on `127.0.0.1`. Treat browser
  sign-in URLs as confidential. **Manage usage** opens `chatgpt.com`.
  API and local connections use your configured address. The model
  and OAuth clients reject HTTP redirects on their own requests.
- **Other apps.** Opening a link or handing a folder to a development
  tool can expose the URL or folder path to the receiving app. Its own
  network and privacy settings apply.

To disable the automatic update check, quit SudoCommander and run the
following command in Terminal. Replace `NO` with `YES` to re-enable it.

```bash
defaults write io.github.sudocommander.SudoCommander SudoCommander.CheckForUpdatesEnabled -bool NO
```

## Local integration

**Opening files.** Pressing Return or double-clicking an executable
local `.sh` file runs it in Terminal with your permissions. Inspect
unfamiliar scripts with **F3** first. The app creates a temporary
`zsh` wrapper in a private folder (mode 0700). It quotes the paths,
opens the wrapper with `open -a Terminal` and lets the wrapper remove
itself and start the script in its own directory.

**External processes.** The app passes explicit argument arrays to
`ssh`, `scp`, `tar`, `gunzip`, `open` and `pbs`. SSH and SCP receive
`--` before the host. A host or username starting with a dash is
rejected. For commands run by a shell on the server, the app quotes
each remote path. SFTP operations use the SSH subsystem. ZIP packing
passes entry names to the system `tar` after `--`.

**Finder and Quick Look.** Get Info sends an AppleScript to Finder,
escaping quotes and backslashes in path strings. Quick Look uses
`QLPreviewPanel`. At launch the app enables its Finder service
**Show in SudoCommander** in the macOS services settings unless an
entry already exists. It asks `pbs` to reload those settings.

## File operations

**Concurrent writers.** Local transfers recheck queued sources after
progress updates and conflict decisions. Detected replacements are
refused. These checks cannot prevent a change between the last check and
the file system operation. Avoid concurrent writers and review any
partial results. See [Data safety](ISSUES.md#data-safety).

**Deletion.** F8 asks for confirmation. On an SSH server or a volume
without a Trash, such as some network shares, confirmed deletion is
permanent. Check the names and location before agreeing.

**Copy and move.** When two folders have the same name, the app merges
their contents ([ADR 0003](docs/adr/0003-merge-instead-of-replace.md)).
A local file copy uses a temporary sibling and an atomic rename.
Replaced files go to the Trash where available. Copies preserve permissions,
ACLs and Finder locks where the destination volume can store them. To
rename a staged copy, the app temporarily lifts its lock and delete-deny
ACL entries. If macOS reports a failure to apply or restore protection,
the app reports the count and names up to three affected items.

**Remote operations.** SFTP publishes a new regular file with a
no-overwrite hard link and replaces an existing regular file by atomic
rename. This requires the corresponding OpenSSH extensions. Replacing
a remote file with a folder involves multiple steps with recovery data.
See [ADR 0013](docs/adr/0013-remote-file-publication.md) and
[ADR 0014](docs/adr/0014-recoverable-directory-publication.md). A rename or
move on the same host checks the destination and requests an SFTP v3
rename to the exact path. Protection against a newly occupied destination
depends on the server honoring that protocol. If SFTP cannot complete the
rename, the app stops that item without retrying via shell `mv`. A move
across server volumes can therefore fail. Other items in a batch can
still succeed. After a lost reply check both paths, including any recovery
locations, before retrying.

**Remote text editor (F4).** For a symbolic link, the editor saves to
the verified regular file whose contents it opened. If the editor cannot
establish that association, it refuses edit access. It checks the entry
and target again before staging and publication. A race remains between
the final check and the SFTP rename.
After a lost reply it reports the recovery locations and disables further
editing. A confirmed save remains a success even if a later recheck requires
reopening. Files viewed or edited on servers may leave temporary local
copies under `$TMPDIR/SudoCommander`. See [ADR 0024](docs/adr/0024-remote-editor-binding.md).

**Synchronize Directories** can replace a folder on a file/folder
conflict and delete destination-only entries. Both actions start
deselected. **All** excludes folder replacements. A replacement that
would overwrite a newer destination file also starts deselected
([ADR 0020](docs/adr/0020-sync-newer-destination-unticked.md)). Review
each direction and each deletion. Recovery via Trash depends on the
volume.

## Measures during development

- The app has no external package dependencies
  ([ADR 0004](docs/adr/0004-no-external-dependencies.md)).
- The project uses `just check` after code changes and `just prepush`
  before pushing. Its review policy calls for independent review of
  security-related changes.
- A pre-commit hook and CI use `gitleaks` to scan for secrets. GitHub
  Actions and the external pre-commit hooks use version tags. The CI
  workflow downloads a specific version of `gitleaks` without a separate
  checksum check.

## Signing of the release builds

The public release workflow requires a Developer ID signature, a secure
timestamp and a stapled Apple notarization ticket for both the app and
disk image. It checks each result before proceeding. A signed test build
can lack a ticket. Check the release notes for the exact artifact. The app
uses the Hardened Runtime and the Apple Events entitlement for Finder's
Get Info ([ADR 0011](docs/adr/0011-apple-events-hardened-runtime.md)).
The build script strips the debug map and checks the app bundle for local
build paths before submission.

For a public download saved in Downloads and an app installed in
Applications, you can inspect the signatures and Gatekeeper assessments
in Terminal. The final two commands require Apple's developer tools.

```bash
codesign --verify --strict --verbose=2 ~/Downloads/SudoCommander.dmg
codesign --verify --deep --strict --verbose=2 /Applications/SudoCommander.app
codesign -dv --verbose=2 /Applications/SudoCommander.app
spctl --assess --type open --context context:primary-signature --verbose=2 ~/Downloads/SudoCommander.dmg
spctl --assess --type execute --verbose=2 /Applications/SudoCommander.app
xcrun stapler validate ~/Downloads/SudoCommander.dmg
xcrun stapler validate /Applications/SudoCommander.app
```

Check the Developer ID authority and team in the signature output.
For a notarized public release, look for an accepted assessment and
valid tickets. If verification fails, stop and check the download source
before opening the app.
