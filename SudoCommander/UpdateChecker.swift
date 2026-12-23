import Foundation
import AppKit

/// Checks GitHub for a newer app release and publishes it for the update banner.
///
/// On app start it asynchronously queries the latest GitHub release (REST API,
/// `releases/latest`) and reports a newer version. The GitHub release is the only
/// source of truth (ADR 0006).
///
/// Endpoint: `https://api.github.com/repos/SudoCommander/SudoCommander/releases/latest`.
/// Fields used: `tag_name` (the version, e.g. "v0.7.069"), `assets[].name` and
/// `assets[].browser_download_url` (the DMG), and `html_url` (the release page,
/// the target when there is no DMG).
///
/// Behavior:
/// - Every app launch makes a fresh network call.
/// - `releases/latest` hides drafts and pre-releases, so only published stable
///   releases are reported.
/// - Opt-out: the UserDefaults flag `SudoCommander.CheckForUpdatesEnabled` set to
///   `false`. There is no UI for it; it is set with `defaults write`.
/// - A non-200 status (404 while the repository is private, 403 or 429 when
///   rate-limited), a decode error or no network: the check fails silently.
/// - The unauthenticated GitHub API allows 60 requests per hour and IP. One check
///   per launch stays far below that; an exceeded limit only skips the check.
@MainActor
final class UpdateChecker: ObservableObject {

    /// A newer release found by the check.
    struct AvailableUpdate: Equatable {
        let version: String      // e.g. "0.6.21" (without the v prefix)
        let releaseURL: URL      // Browser target: the DMG download, or the release page without a DMG
    }

    /// The newer release to announce, or `nil` if none was found or the banner was dismissed.
    @Published var availableUpdate: AvailableUpdate?

    /// The GitHub releases API endpoint of the org repository.
    ///
    /// A fixed constant, not external input, so the URL allowlist check does not
    /// apply to it. That check covers only the release URL the browser opens.
    private let latestReleaseURL = URL(
        string: "https://api.github.com/repos/SudoCommander/SudoCommander/releases/latest"
    )!
    private let enabledKey = "SudoCommander.CheckForUpdatesEnabled"
    /// Hard size limit for the release response, against a huge or malicious body.
    ///
    /// A `releases/latest` JSON is typically a few KB, release notes included.
    /// 256 KiB is a generous margin; the read loop aborts beyond it.
    private let maxResponseBytes = 256 * 1024

    /// The running app's version from the bundle's Info dictionary.
    ///
    /// Falls back to `"0.0.0"` when the bundle reports no version (e.g. in the
    /// test bundle).
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// Queries the latest GitHub release and sets `availableUpdate` if it is newer than the running app.
    ///
    /// Called by `AppViewModel.init()` via `Task { ... }`.
    /// Makes a fresh network call on every start (no throttle),
    /// respects the opt-out flag and swallows all network/decode errors.
    func checkAtStartup() async {
        let defaults = UserDefaults.standard

        // Opt-out
        if defaults.object(forKey: enabledKey) != nil,
           defaults.bool(forKey: enabledKey) == false {
            return
        }

        // Read the release response as a byte stream, so the check can stop
        // early if the server sends far more than expected (defense in depth
        // against a compromised server or a gzip bomb).
        var request = URLRequest(url: latestReleaseURL)
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("SudoCommander/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let asyncBytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        } catch {
            return  // silent failure (offline, DNS, TLS …)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
        // Check Content-Length before reading the body: an honest oversized
        // response is refused without a download, and the cap in the read loop
        // below catches a server that lies.
        if http.expectedContentLength > Int64(maxResponseBytes) { return }

        var data = Data()
        data.reserveCapacity(1024)
        do {
            for try await byte in asyncBytes {
                data.append(byte)
                if data.count > maxResponseBytes { return }
            }
        } catch {
            return
        }

        guard let (latestVersion, url) = Self.parseLatestRelease(from: data),
              Self.isVersion(latestVersion, newerThan: currentVersion) else {
            return
        }
        availableUpdate = AvailableUpdate(version: latestVersion, releaseURL: url)
    }

    /// Opens the release URL of `availableUpdate` in the default browser and hides the banner.
    ///
    /// The URL is usually the direct DMG download
    /// (`.../releases/download/v$VERSION/SudoCommander.dmg`), so the browser starts
    /// the download at once. A release without a DMG opens its release page.
    /// Invalid URLs never get here: `parseLatestRelease(from:)` filters them
    /// (`isAcceptableReleaseURL`).
    ///
    /// Public artifacts are expected to be Developer-ID signed and notarized.
    /// Private test builds rely on macOS' explicit "Open Anyway" confirmation
    /// instead of stripping the quarantine attribute programmatically.
    func openReleasePage() {
        guard let update = availableUpdate else { return }
        NSWorkspace.shared.open(update.releaseURL)
        availableUpdate = nil
    }

    /// Hides the update banner without a fresh check (user clicks the X).
    ///
    /// The next check runs at the next app launch.
    func dismiss() {
        availableUpdate = nil
    }

    // MARK: - Version comparison

    /// Compares two semantic version strings (`major.minor.patch[-prerelease]`).
    ///
    /// Numeric dot components are compared numerically with missing trailing parts
    /// treated as zero (`1.0` equals `1.0.0`, `0.6.10` > `0.6.9`). A prerelease
    /// suffix sorts before the corresponding stable release (`1.0.0-rc.1` < `1.0.0`).
    ///
    /// The function is pure (no state, no side effect) and `nonisolated`, so tests
    /// and any thread can call it.
    ///
    /// - Parameters:
    ///   - candidate: The version to test, e.g. the latest release.
    ///   - reference: The version to compare against, e.g. the running app.
    /// - Returns: `true` when `candidate` is strictly greater than `reference`.
    nonisolated static func isVersion(_ candidate: String, newerThan reference: String) -> Bool {
        guard let lhs = parseSemVer(candidate) else { return false }
        guard !reference.isEmpty else { return true }
        guard let rhs = parseSemVer(reference) else { return false }
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let leftPart = index < lhs.core.count ? lhs.core[index] : 0
            let rightPart = index < rhs.core.count ? rhs.core[index] : 0
            if leftPart != rightPart { return leftPart > rightPart }
        }
        // Core versions are equal: a stable release beats a prerelease.
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return true
        case (.some, nil): return false
        case (.some(let leftPre), .some(let rightPre)):
            return leftPre.compare(rightPre, options: .numeric) == .orderedDescending
        }
    }

    private nonisolated static func parseSemVer(_ raw: String) -> (label: String, core: [Int], prerelease: String?)? {
        let label = stripLeadingVersionPrefix(raw)
        let build = label.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        guard let version = build.first, build.count == 1 || validIdentifiers(build[1]) else { return nil }
        let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = parts.first, !core.isEmpty, parts.count == 1 || validIdentifiers(parts[1]) else { return nil }
        let numbers = core.split(separator: ".", omittingEmptySubsequences: false)
        var values: [Int] = []
        for number in numbers {
            guard !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(number) else { return nil }
            values.append(value)
        }
        return (label, values, parts.count == 2 ? String(parts[1]) : nil)
    }

    private nonisolated static func validIdentifiers(_ suffix: Substring) -> Bool {
        !suffix.isEmpty && suffix.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
            }
        }
    }

    private nonisolated static func stripLeadingVersionPrefix(_ raw: String) -> String {
        if raw.hasPrefix("v") || raw.hasPrefix("V") {
            return String(raw.dropFirst())
        }
        return raw
    }

    /// Returns whether a release URL is safe to open in the browser.
    ///
    /// Accepts only URLs that `NSWorkspace.shared.open(_:)` can open without concern
    /// and discards everything else. This guards against a tampered release
    /// response that could otherwise trigger arbitrary URL handlers
    /// (`javascript:`, `file://`, `claude://`, `ssh://`, `vscode://` …).
    ///
    /// Allowlist:
    /// - The scheme must be `https`.
    /// - The host must be `github.com` or one of its subdomains (`gist.github.com`
    ///   included). Other domains, such as `raw.githubusercontent.com`, are
    ///   refused: the release link always points to `github.com/.../releases/...`.
    nonisolated static func isAcceptableReleaseURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "github.com" || host.hasSuffix(".github.com")
    }
}

// MARK: - GitHub release parsing

extension UpdateChecker {
    /// Extracts the version and the download target from a GitHub `releases/latest` response.
    ///
    /// It is pure and `nonisolated`, so tests call it directly.
    /// - Version = a validated numeric core with optional prerelease/build, without one leading v/V.
    /// - Target URL = the `.dmg` asset URL (direct download); if a DMG is missing,
    ///   it falls back to the release page (`html_url`).
    /// - The URL must pass the allowlist (github.com); otherwise the result is `nil`.
    ///
    /// - Parameter data: The raw JSON response body.
    /// - Returns: The version and target URL, or `nil` if the JSON cannot be decoded,
    ///   the tag is empty, or the URL is invalid or not allowlisted.
    nonisolated static func parseLatestRelease(from data: Data) -> (version: String, url: URL)? {
        guard let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else { return nil }
        guard let version = parseSemVer(release.tagName)?.label else { return nil }
        let dmg = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
        let urlString = dmg?.browserDownloadURL ?? release.htmlURL
        guard let url = URL(string: urlString), isAcceptableReleaseURL(url) else { return nil }
        return (version, url)
    }
}

/// Excerpt of the GitHub `releases/latest` response (only what we need).
private struct GitHubRelease: Decodable {
    let tagName: String
    let htmlURL: String
    let assets: [Asset]

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: String
        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case assets
    }
}
