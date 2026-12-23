import XCTest
@testable import SudoCommander

/// `UpdateChecker` without the network: version comparison, the release-URL
/// allowlist and the parsing of the GitHub `releases/latest` answer. The real
/// API is external state, so no test calls it.
final class UpdateCheckerTests: XCTestCase {

    // MARK: - Standard cases

    func test_PatchVersionDiff_IsNewer() {
        XCTAssertTrue(UpdateChecker.isVersion("0.6.21", newerThan: "0.6.20"))
        XCTAssertFalse(UpdateChecker.isVersion("0.6.20", newerThan: "0.6.21"))
    }

    func test_MinorVersionDiff_IsNewer() {
        XCTAssertTrue(UpdateChecker.isVersion("0.7.0", newerThan: "0.6.99"))
        XCTAssertFalse(UpdateChecker.isVersion("0.6.99", newerThan: "0.7.0"))
    }

    func test_MajorVersionDiff_IsNewer() {
        XCTAssertTrue(UpdateChecker.isVersion("1.0.0", newerThan: "0.99.99"))
        XCTAssertFalse(UpdateChecker.isVersion("0.99.99", newerThan: "1.0.0"))
    }

    func test_SameVersion_IsNotNewer() {
        XCTAssertFalse(UpdateChecker.isVersion("0.6.20", newerThan: "0.6.20"))
    }

    // MARK: - Numeric comparison (no lexicographic behavior)

    /// Compared as plain strings, "0.6.10" sorts before "0.6.9" ("1" < "9").
    /// The `.numeric` comparison gets 10 > 9.
    func test_NumericCompare_TwoDigitVsOneDigit() {
        XCTAssertTrue(UpdateChecker.isVersion("0.6.10", newerThan: "0.6.9"))
        XCTAssertTrue(UpdateChecker.isVersion("0.6.20", newerThan: "0.6.9"))
        XCTAssertFalse(UpdateChecker.isVersion("0.6.9", newerThan: "0.6.10"))
    }

    func test_NumericCompare_ThreeDigitVsTwoDigit() {
        XCTAssertTrue(UpdateChecker.isVersion("0.6.100", newerThan: "0.6.99"))
        XCTAssertFalse(UpdateChecker.isVersion("0.6.99", newerThan: "0.6.100"))
    }

    // MARK: - Robustness against edge cases

    func test_EmptyStrings_AreNotNewer() {
        XCTAssertFalse(UpdateChecker.isVersion("", newerThan: "0.6.20"))
        XCTAssertFalse(UpdateChecker.isVersion("", newerThan: ""))
    }

    /// The "0.0.0" fallback for the current version must be beaten by
    /// any real release version.
    func test_CurrentVersionFallback_IsZeroZeroZero_IsBeatenByAnything() {
        XCTAssertTrue(UpdateChecker.isVersion("0.0.1", newerThan: "0.0.0"))
    }

    // MARK: - URL allowlist (Security)

    func test_AcceptableReleaseURL_AcceptsGithubReleasePage() {
        let url = URL(string: "https://github.com/SudoCommander/SudoCommander/releases/tag/v0.6.23")!
        XCTAssertTrue(UpdateChecker.isAcceptableReleaseURL(url))
    }

    func test_AcceptableReleaseURL_AcceptsGithubSubdomain() {
        // The releases API returns github.com URLs; subdomains such as
        // gist.github.com pass as well.
        let url = URL(string: "https://gist.github.com/hawi42-code/abc")!
        XCTAssertTrue(UpdateChecker.isAcceptableReleaseURL(url))
    }

    func test_AcceptableReleaseURL_RejectsHTTP() {
        let url = URL(string: "http://github.com/SudoCommander/SudoCommander/releases")!
        XCTAssertFalse(UpdateChecker.isAcceptableReleaseURL(url))
    }

    func test_AcceptableReleaseURL_RejectsJavaScriptScheme() {
        let url = URL(string: "javascript:alert(1)")!
        XCTAssertFalse(UpdateChecker.isAcceptableReleaseURL(url))
    }

    func test_AcceptableReleaseURL_RejectsFileScheme() {
        let url = URL(string: "file:///etc/passwd")!
        XCTAssertFalse(UpdateChecker.isAcceptableReleaseURL(url))
    }

    func test_AcceptableReleaseURL_RejectsCustomSchemes() {
        for raw in [
            "claude://code/new?folder=/",
            "ssh://attacker.example/",
            "vscode://file/etc/passwd",
            "x-app://action"
        ] {
            let url = URL(string: raw)!
            XCTAssertFalse(UpdateChecker.isAcceptableReleaseURL(url),
                           "Scheme in \(raw) must be rejected")
        }
    }

    /// A host that only contains or ends in "github.com" must not pass. The
    /// check uses `hasSuffix(".github.com")` with the leading dot; a plain
    /// `hasSuffix("github.com")` would accept "attackergithub.com".
    func test_AcceptableReleaseURL_RejectsHostSuffixSpoofing() {
        let urls = [
            "https://github.com.attacker.com/foo",
            "https://attackergithub.com/foo",
            "https://github.com.evil/foo"
        ]
        for raw in urls {
            let url = URL(string: raw)!
            XCTAssertFalse(UpdateChecker.isAcceptableReleaseURL(url),
                           "host spoof in \(raw) must be rejected")
        }
    }

    // MARK: - GitHub release parsing

    /// A minimal `releases/latest` answer with the fields the parser reads.
    private func releaseJSON(tag: String, assetName: String, assetURL: String, html: String) -> Data {
        Data(#"""
        {
          "tag_name": "\#(tag)",
          "html_url": "\#(html)",
          "assets": [
            { "name": "\#(assetName)", "browser_download_url": "\#(assetURL)" }
          ]
        }
        """#.utf8)
    }

    func test_ParseLatestRelease_ExtractsVersionAndDmgURL() {
        let data = releaseJSON(
            tag: "v0.7.069",
            assetName: "SudoCommander.dmg",
            assetURL: "https://github.com/SudoCommander/SudoCommander/releases/download/v0.7.069/SudoCommander.dmg",
            html: "https://github.com/SudoCommander/SudoCommander/releases/tag/v0.7.069")
        let result = UpdateChecker.parseLatestRelease(from: data)
        XCTAssertEqual(result?.version, "0.7.069", "tag_name without leading v")
        XCTAssertEqual(result?.url.absoluteString,
                       "https://github.com/SudoCommander/SudoCommander/releases/download/v0.7.069/SudoCommander.dmg")
    }

    func test_ParseLatestRelease_NoDmg_FallsBackToReleasePage() {
        let data = releaseJSON(
            tag: "v0.7.070",
            assetName: "SudoCommander.zip",
            assetURL: "https://github.com/SudoCommander/SudoCommander/releases/download/v0.7.070/SudoCommander.zip",
            html: "https://github.com/SudoCommander/SudoCommander/releases/tag/v0.7.070")
        let result = UpdateChecker.parseLatestRelease(from: data)
        XCTAssertEqual(result?.version, "0.7.070")
        XCTAssertEqual(result?.url.absoluteString,
                       "https://github.com/SudoCommander/SudoCommander/releases/tag/v0.7.070",
                       "without a .dmg asset → release page")
    }

    func test_ParseLatestRelease_RejectsNonGithubAssetURL() {
        // A foreign URL in the answer must fail the allowlist.
        let data = releaseJSON(
            tag: "v9.9.9",
            assetName: "SudoCommander.dmg",
            assetURL: "https://evil.example/SudoCommander.dmg",
            html: "https://evil.example/release")
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: data))
    }

    func test_ParseLatestRelease_GarbageOrEmpty_ReturnsNil() {
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: Data("nonsense".utf8)))
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: Data()))
        // tag_name empty → nil
        let noTag = Data(#"{ "tag_name": "", "html_url": "https://github.com/x", "assets": [] }"#.utf8)
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: noTag))
    }

    func test_AcceptableReleaseURL_CaseInsensitiveSchemeAndHost() {
        let url = URL(string: "HTTPS://GitHub.com/foo/releases")!
        XCTAssertTrue(UpdateChecker.isAcceptableReleaseURL(url))
    }

    func test_SemVer_PrereleaseTwoComponentAndUppercaseVTag() {
        XCTAssertFalse(UpdateChecker.isVersion("1.0.0-rc.1", newerThan: "1.0.0"),
                       "a prerelease must not be considered newer than its stable release")
        XCTAssertTrue(UpdateChecker.isVersion("1.0.0", newerThan: "1.0.0-rc.1"))
        XCTAssertFalse(UpdateChecker.isVersion("1.0.0", newerThan: "1.0"),
                       "1.0 and 1.0.0 are equal")
        XCTAssertFalse(UpdateChecker.isVersion("1.0", newerThan: "1.0.0"))
        let data = releaseJSON(
            tag: "V1.2.0-dev",
            assetName: "SudoCommander.dmg",
            assetURL: "https://github.com/SudoCommander/SudoCommander/releases/download/V1.2.0-dev/SudoCommander.dmg",
            html: "https://github.com/SudoCommander/SudoCommander/releases/tag/V1.2.0-dev")
        XCTAssertEqual(UpdateChecker.parseLatestRelease(from: data)?.version, "1.2.0-dev",
                       "strip only leading v/V, never trailing characters")
    }

    func test_ReleaseResponse_RejectsMalformedVersionsBeforeComparison() {
        let link = "https://github.com/SudoCommander/SudoCommander/releases/latest"
        for tag in ["v-", "vv", "v-1", "v+-", "v1..2", "v1.x", "1.0-", "1.0+"] {
            let data = releaseJSON(tag: tag, assetName: "package.dmg", assetURL: link, html: link)
            XCTAssertNil(UpdateChecker.parseLatestRelease(from: data), tag)
        }
        for version in ["0.7.070", "1.0", "1.0.0-rc.1+build.2"] {
            let data = releaseJSON(tag: "v" + version, assetName: "package.dmg", assetURL: link, html: link)
            XCTAssertEqual(UpdateChecker.parseLatestRelease(from: data)?.version, version)
        }
    }
}
