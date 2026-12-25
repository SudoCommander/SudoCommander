import XCTest
@testable import SudoCommander

final class CopilotDocumentClientTests: XCTestCase {
    private let first = CopilotDocumentSource(id: 5, fileID: 47, name: "Alpha.txt", location: "Line 1", text: "Public text")
    private let second = CopilotDocumentSource(id: 8, fileID: 49, name: "Beta.pdf", location: "Page 3", text: "On the page")
    private let answer = """
    {"trainings":[{"title":"Topic","summary":"A: \\"test\\": 2","audience":"All","objectives":"Learn","sourceIds":[5,8]}]}
    """
    private typealias ProtocolType = CopilotDocumentProtocol

    private func request(_ provider: CopilotProvider = .local, followUp: Bool = false,
                         sources: [CopilotDocumentSource]? = nil) throws -> CopilotDocumentRequest {
        let address = provider == .api ? "https://example.invalid/v1" : provider.defaultEndpoint
        let endpoint = try CopilotEndpoint(provider, address: address)
        let recipient = CopilotAnalysisRecipient(endpoint: endpoint, model: "test-model", account: nil, revision: "local-only")
        return .init(question: "What do I learn?", sources: sources ?? [first, second], followUp: followUp,
                     recipient: recipient, german: true)
    }

    func test_AllConnections_OnlyApprovedFieldsStrictSchemaAndStorageOff() async throws {
        for provider in [CopilotProvider.api, .local, .chatGPT] {
            let input = try request(provider)
            let client = CopilotClient { [answer] operation in
                let data = try XCTUnwrap(operation.httpBody)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(object["store"] as? Bool, false)
                XCTAssertNil(object["tools"])
                let chat = provider == .chatGPT
                let format = try XCTUnwrap(object[chat ? "text" : "response_format"] as? [String: Any])
                let spec = try XCTUnwrap(format[chat ? "format" : "json_schema"] as? [String: Any])
                XCTAssertEqual(spec["strict"] as? Bool, true)
                XCTAssertEqual(spec["name"] as? String, "training_report")
                let messages = try XCTUnwrap(object[chat ? "input" : "messages"] as? [[String: String]])
                XCTAssertEqual(messages.map { $0["role"] }, chat ? ["user"] : ["system", "user"])
                let content = try XCTUnwrap(messages.last?["content"])
                let projection = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
                XCTAssertEqual(Set(projection.keys), ["question", "sources"])
                XCTAssertEqual(projection["question"] as? String, input.question)
                let rows = try XCTUnwrap(projection["sources"] as? [[String: Any]])
                XCTAssertEqual(rows.compactMap { $0["id"] as? Int }, [5, 8])
                XCTAssertEqual(rows.compactMap { $0["text"] as? String }, input.sources.map(\.text))
                for row in rows { XCTAssertEqual(Set(row.keys), ["id", "name", "location", "text"]) }
                if chat {
                    let part: [String: Any] = ["type": "message", "content": [["type": "output_text", "text": answer]]]
                    let completed: [String: Any] = ["status": "completed", "output": [part]]
                    let event = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": completed])
                    return Data("data: ".utf8) + event
                }
                let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": answer]]
                return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
            }
            let report = try await client.documentReport(input, token: provider == .local ? "" : "test-credential")
            XCTAssertEqual(report.sources, input.sources)
            XCTAssertEqual(report.findings.first?.sourceIDs, [5, 8])
            XCTAssertEqual(report.findings.first?.summary, #"A: "test": 2"#)
        }
    }

    func test_Report_RejectsMissingInventedDuplicatedOrExecutableFields() throws {
        let input = try request()
        for ids in ["", "8", "5,5,8", "true,8", "5,8,7", "8,0", "47,49", #""5",8"#] {
            let candidate = answer.replacingOccurrences(of: "5,8", with: ids)
            XCTAssertThrowsError(try ProtocolType.parse(candidate, for: input, token: ""), ids)
        }
        for change in [#""title":"Other","title":"Topic""#, #""action":"move","title":"Topic""#, #""title":"A\nB""#,
                       #""title":"  ""#, #""title":"\u202eabc""#, #""title":"bad\u0000""#] {
            let candidate = answer.replacingOccurrences(of: #""title":"Topic""#, with: change)
            XCTAssertThrowsError(try ProtocolType.parse(candidate, for: input, token: ""))
        }
        XCTAssertThrowsError(try ProtocolType.parse(answer, for: input, token: "Learn"))
        XCTAssertThrowsError(try ProtocolType.parse(answer + answer, for: input, token: ""))
        XCTAssertThrowsError(try ProtocolType.parse(answer, for: request(sources: [first, second, first]), token: ""))
    }

    func test_FollowUp_MayCiteOneDocumentButMustStillReferToAnApprovedPassage() throws {
        let candidate = answer.replacingOccurrences(of: "5,8", with: "8")
            .replacingOccurrences(of: "Learn", with: "").replacingOccurrences(of: "All", with: "")
        XCTAssertThrowsError(try ProtocolType.parse(candidate, for: request(), token: ""))
        let report = try ProtocolType.parse(candidate, for: request(followUp: true), token: "")
        XCTAssertEqual(report.findings.first?.sourceIDs, [8])
        XCTAssertThrowsError(try ProtocolType.parse(candidate, for: request(followUp: true, sources: [first]), token: ""))
    }

    func test_GeneralReport_CanOmitCourseDetailsButStillMustCiteEveryDocument() throws {
        let input = try request()
        let general = answer.replacingOccurrences(of: "Learn", with: "").replacingOccurrences(of: "All", with: "")
        let report = try ProtocolType.parse(general, for: input, token: "")
        XCTAssertEqual(report.findings.first?.sourceIDs, [5, 8])
        XCTAssertEqual(report.findings.first?.objectives, "")
        XCTAssertThrowsError(try ProtocolType.parse(general.replacingOccurrences(of: "5,8", with: "8"), for: input, token: ""))
    }

    func test_Projection_EnforcesUTF16WithFileNamesAndLocationsAndNeverSendsKeyOrPath() throws {
        let exact = first.replacingText(String(repeating: "m", count: 60_000 - first.replacingText("").characterCount))
        let over = exact.replacingText(exact.text.dropLast() + "🙂")
        XCTAssertNoThrow(try ProtocolType.input(request(sources: [exact]), token: ""))
        let bad = CopilotDocumentSource(id: 1, fileID: 1, name: "Info.md", location: "/tmp/other.md", text: "hello")
        for sources in [[], [first, first], [over], [bad], [first.replacingText(" ")]] {
            XCTAssertThrowsError(try ProtocolType.input(request(sources: sources), token: ""))
        }
        XCTAssertThrowsError(try ProtocolType.input(request(), token: first.text))
        let many = (1...121).map { CopilotDocumentSource(id: $0, fileID: 1, name: "A.md", location: "L1", text: "Z") }
        XCTAssertNoThrow(try ProtocolType.input(request(sources: Array(many.prefix(120))), token: ""))
        XCTAssertThrowsError(try ProtocolType.input(request(sources: many), token: ""))
    }
}
