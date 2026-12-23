import XCTest
@testable import SudoCommander

@MainActor
final class FeedbackTests: XCTestCase {
    private let project = "https://github.com/SudoCommander/SudoCommander"
    private let context = FeedbackContext(version: "0.10.2 beta", system: "14.8.7")

    func test_BugLinkOnlyPrefillsTheTwoVisibleVersions() throws {
        let url = try XCTUnwrap(FeedbackTopic.bug.url(context))
        XCTAssertEqual(url.absoluteString, project + "/issues/new?template=bug.yml&app_version=0.10.2%20beta&macos_version=14.8.7")
        let current = FeedbackContext.current
        XCTAssertEqual(current.version, AppViewModel.displayVersion)
        XCTAssertTrue(current.system.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil)
        XCTAssertFalse(current.version.contains("("))
    }

    func test_FeatureAndQuestionOnlyChooseATemplate() {
        XCTAssertEqual(FeedbackTopic.feature.url(context)?.absoluteString, project + "/issues/new?template=feature.yml")
        XCTAssertEqual(FeedbackTopic.question.url(context)?.absoluteString, project + "/issues/new?template=question.yml")
        XCTAssertEqual(FeedbackTopic.project.absoluteString, project)
    }

    func test_SecurityNeverRoutesThroughIssuesOrPrefillsDetails() {
        XCTAssertEqual(FeedbackTopic.security.url(context)?.absoluteString, project + "/blob/main/SECURITY.md")
        XCTAssertNil(FeedbackTopic.security.template(context))
        XCTAssertEqual(FeedbackTopic.knownIssues.url(context)?.absoluteString, project + "/blob/main/ISSUES.md")
        XCTAssertNil(FeedbackTopic.knownIssues.template(context))
    }

    func test_LocalTemplatesMatchTheSelectedFormAndLanguage() throws {
        let german = Bundle.main.preferredLocalizations.first == "de"
        let bug = try XCTUnwrap(FeedbackTopic.bug.template(context))
        XCTAssertTrue(bug.contains("SudoCommander 0.10.2 beta"))
        XCTAssertTrue(bug.contains("macOS 14.8.7"))
        XCTAssertTrue(bug.contains(german ? "Schritte zum Nachstellen" : "Steps to reproduce"))
        for item in [FeedbackTopic.question, .feature] {
            let template = try XCTUnwrap(item.template(context))
            XCTAssertTrue(template.hasPrefix(item.title))
            XCTAssertFalse(template.contains(context.system))
            XCTAssertFalse(template.contains(context.version))
        }
        XCTAssertEqual(FeedbackTopic.security.title, german ? "Sicherheitslücke melden" : "Report a Vulnerability")
        XCTAssertEqual(FeedbackTopic.feature.title, german ? "Verbesserung vorschlagen" : "Suggest an Improvement")
    }
}
