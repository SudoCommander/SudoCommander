import Foundation
import AppKit

/// Runs an executable `.sh` file (on double-click) in Terminal.app, with the file's folder as working directory.
///
/// It writes a self-deleting `.command` wrapper and opens it with `/usr/bin/open -a Terminal`,
/// not with AppleScript (`do script`):
///  - `open` opens exactly one window, even on a cold start. On a cold start, `do script` adds its
///    own window to Terminal's startup window (see `openTerminalHere`).
///  - It needs no Apple Events automation permission for Terminal.
///  - The wrapper first deletes itself and its temporary folder. It then changes into the script's
///    folder (`cd`) and runs the script, whose shebang selects the interpreter.
enum ShellScriptLauncher {

    /// Returns whether the URL is a local, executable `.sh` file that a double-click should run.
    ///
    /// A folder named "….sh" does not count. "Executable" means the current user may execute the file.
    static func isExecutableShellScript(_ url: URL) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() == "sh" else { return false }
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return false }
        return fileManager.isExecutableFile(atPath: url.path)
    }

    /// Quotes a string for safe use as a single shell word.
    ///
    /// The string is wrapped in single quotes, and each `'` becomes `'\''`.
    /// Spaces, quotes and backslashes then stay literal.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Starts an executable shell script in a new Terminal.app window with its folder as working directory.
    ///
    /// Writes a self-deleting `.command` wrapper to a private temporary folder and opens it with
    /// `/usr/bin/open -a Terminal`.
    ///
    /// - Parameters:
    ///   - url: The script to run.
    ///   - onFailure: Called on the main actor with a message if `open` exits with a non-zero status.
    /// - Throws: An error from `FileManager` or `String.write` if the temporary folder or wrapper cannot be
    ///   created, or from `Process.run()` if `open` cannot be launched. A temporary folder that was
    ///   already created is removed before the error is rethrown.
    static func runInTerminal(_ url: URL,
                              onFailure: @escaping @Sendable @MainActor (String) -> Void = { _ in }) throws {
        let fileManager = FileManager.default
        let scriptDir = url.deletingLastPathComponent()
        let tempDir = fileManager.temporaryDirectory
            .appendingPathComponent("SudoCommander.TerminalRun.\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: NSNumber(value: 0o700)])
        let commandURL = tempDir.appendingPathComponent("run.command")
        // The wrapper first removes itself and its temporary folder; a running
        // script may delete its own file. It then changes into the script's
        // folder and runs the script.
        let wrapper = """
        #!/bin/zsh
        /bin/rm -f -- \(shellQuote(commandURL.path))
        /bin/rmdir -- \(shellQuote(tempDir.path)) 2>/dev/null || true
        cd -- \(shellQuote(scriptDir.path)) || exit $?
        \(shellQuote(url.path))
        exit $?
        """
        do {
            try wrapper.write(to: commandURL, atomically: true, encoding: .utf8)
            try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o700)],
                                          ofItemAtPath: commandURL.path)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", "Terminal", commandURL.path]
            // If `open` fails (Terminal missing or blocked by MDM), the wrapper
            // never runs and would linger. Clean up here and report the failure.
            process.terminationHandler = { proc in
                guard proc.terminationStatus != 0 else { return }
                try? FileManager.default.removeItem(at: tempDir)
                Task { @MainActor in
                    onFailure(String(localized: "Terminal could not be opened — is Terminal.app present?"))
                }
            }
            try process.run()
        } catch {
            try? fileManager.removeItem(at: tempDir)
            throw error
        }
    }
}
