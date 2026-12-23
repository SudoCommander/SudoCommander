# Installing SudoCommander

SudoCommander 0.10.2 beta requires **Apple Silicon** and **macOS 14
(Sonoma) or later**. The app runs natively on arm64. Intel Macs are
unsupported. You can manage files and use local Copilot commands without
an account.

## Install the beta

If you already have SudoCommander open, save changes, finish transfers
and quit it first.

1. Use the disk image supplied by the test organizer or download
   `SudoCommander.dmg` from the
   [0.10.2 release page](https://github.com/SudoCommander/SudoCommander/releases/tag/v0.10.2).
   While the repository is private, the link requires access. The source
   archives contain project files only.
2. If the release lists a SHA-256 checksum, compare it with your download.
   For a file in Downloads, run `shasum -a 256 ~/Downloads/SudoCommander.dmg`
   in Terminal. Stop if the values differ.
3. Open the disk image, drag **SudoCommander.app** onto **Applications**
   and wait for the copy to finish. Eject the image in Finder.
4. Open **SudoCommander** from Applications. If macOS asks whether to open
   the downloaded app, check its name and source before choosing **Open**.
   Check that **SudoCommander → About SudoCommander** shows **0.10.2 beta**.

**If macOS cannot verify the app or blocks it, stop.** Check the release
notes, download source and [signature](SECURITY.md#signing-of-the-release-builds).
Leave macOS security settings in place. A Developer ID signature alone
does not establish that a test build has passed Apple notarization.

## First use

English is the default. Choose **Language → Deutsch** and confirm the restart
to switch to German. Finish active file operations and save edits first.

- **Copilot** opens on the right with **⌃⇧P**. It starts offline. Try
  `Select all PDF files` in a local folder and press **⌘↩**. Review
  [Copilot and privacy](SECURITY.md#copilot-and-privacy) before connecting
  a service. See also the [German Copilot guide](docs/copilot.md).
- **SSH/SFTP** uses the system OpenSSH client and your `~/.ssh/config`.
  Use a regular account with noninteractive authentication. Verify a new
  host's fingerprint with the server administrator before connecting.
  Directory listings require GNU `find -printf` on the server. Uploads,
  moves and renames require compatible SFTP support. A server that only
  offers SFTP without shell commands cannot provide a full pane.
- **SMB** uses the macOS connection dialog. **Open in …** lists supported
  tools already installed on your Mac.

## Updates

By default the app checks GitHub at launch. The banner opens a download
or release page in your browser. The check compares version numbers
such as `0.10.2` and ignores the internal build number. The check runs
without GitHub credentials. A private repository, an offline Mac or
an unavailable release can all prevent a banner from appearing.
[Network connections](SECURITY.md#network-connections) explains how to
disable the check.

To update, save your work, let transfers finish and quit the app. Follow the
installation steps above, replacing the copy in Applications. Check the
version again after opening it. Saved tabs and connections can carry
over to the replacement.

## Remove saved connections

Do this **before** uninstalling or resetting preferences. Closing the
sidebar clears the conversation and draft. Choosing **Offline** leaves
saved credentials in Keychain.

1. Open Copilot with **⌃⇧P** and click the gear. Under **Folder Analysis**,
   set **Default Scope** to **Ask Every Time**. This also revokes permission
   to skip list review. Turn off **Direct mode** if you no longer want it.
2. For **ChatGPT**, choose **Load ChatGPT Account** if offered. Check the
   active account, choose **Sign Out** and wait for the result. Repeat for
   other signed-in accounts. Signing out clears that account's local
   session after a successful Keychain update. Its registration and label
   can remain in the account menu. If remote revocation is unconfirmed,
   review the app's access in ChatGPT settings.
3. For **API key** or **Local model**, check the provider and **Base URL**.
   Choose **Remove Key** and wait for confirmation. For a previous address,
   enter that exact base URL, leave the key field blank and choose
   **Save Connection** to select its saved key. Repeat for each address.
   Removing the local copy leaves the key valid at the provider. Revoke
   it there if you no longer use it.

## Uninstall

Quit all copies of the app with **⌘Q** and move **SudoCommander.app** from
Applications to the Trash. Keep any reports or other documents you need.
They remain in the folders where you saved them.

For a clean settings reset, the following optional Terminal command deletes
the app's preferences for this Mac user, including saved tabs, language,
column widths, server addresses and Copilot settings. Keychain items survive
this command.

```bash
defaults delete io.github.sudocommander.SudoCommander
```

If you also want to remove residual data, review these locations first.
In Finder use **Go → Go to Folder** for paths starting with `~`.

- **Keychain Access** can show remaining entries for the service
  `io.github.sudocommander.SudoCommander.Copilot`. The `chatgpt.v1` entry
  holds **all** ChatGPT registrations for this user. Deleting it affects
  every account and does not revoke access at the provider.
- App-specific caches may remain under `~/Library/Caches/` and
  `~/Library/HTTPStorages/` in folders named
  `io.github.sudocommander.SudoCommander`. The empty coordination file
  `~/Library/Application Support/SudoCommander/chatgpt.lock` holds no
  credentials.
- Temporary copies of files viewed or edited on servers may remain under
  `$TMPDIR/SudoCommander`. Check for unsaved work before removing any copies.
  Leave active OpenSSH connection sockets alone.

For ordinary problems, use [GitHub Issues](https://github.com/SudoCommander/SudoCommander/issues).
Report security concerns through the [private reporting channel](SECURITY.md#reporting-a-vulnerability).
