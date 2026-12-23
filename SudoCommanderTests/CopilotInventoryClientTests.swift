import XCTest
@testable import SudoCommander

final class CopilotInventoryClientTests: XCTestCase {
    private let rename = #"{"kind":"rename","ids":[1],"isTarget":false,"folder":"","name":"Updated.pdf"}"#

    private func wrapped(_ steps: String, review: Bool = false, message: String = "") -> String {
        #"{"message":"\#(message)","review":\#(review),"steps":[\#(steps)]}"#
    }

    private func inventory(relative: String = "Sample.pdf") throws -> CopilotInventory {
        let root = URL(fileURLWithPath: "/private/test/root")
        let request = CopilotInventoryRequest(source: root, destination: nil, scope: .active, recursive: false, selection: [])
        var info = stat()
        info.st_mode = S_IFREG
        info.st_ino = 100
        info.st_size = 1000
        let stamp = try CopilotFileStamp(info)
        let entry = CopilotInventoryEntry(id: 1, isTarget: false, relativePath: relative,
                                          url: root.appendingPathComponent(relative), stamp: stamp)
        info.st_mode = S_IFDIR
        return try CopilotInventory(request: request, sourceStamp: CopilotFileStamp(info), destinationStamp: nil,
                                    entries: [entry], skipped: 3, truncated: true)
    }

    func test_Reply_OnlyOneOfAnswerReviewOrPlanWithoutExtraParameters() throws {
        XCTAssertEqual(try CopilotClient.inventoryReply(wrapped("", message: "OK")), .answer("OK"))
        XCTAssertEqual(try CopilotClient.inventoryReply(wrapped("", review: true, message: "Explain")), .review("Explain"))
        XCTAssertEqual(try CopilotClient.inventoryReply(wrapped(rename)),
                       .plan([.init(kind: .rename, ids: [1], isTarget: false, folder: "", name: "Updated.pdf")]))
        for invalid in [wrapped(""), wrapped(rename, message: "Done"), wrapped(rename, review: true),
                        wrapped(rename + "," + rename), wrapped(rename.replacingOccurrences(of: "rename", with: "delete")),
                        wrapped(rename.replacingOccurrences(of: "[1]", with: "[0]")),
                        wrapped(rename.replacingOccurrences(of: "[1]", with: "[true]")),
                        wrapped(rename.replacingOccurrences(of: "[1]", with: "[251]")),
                        wrapped(rename.replacingOccurrences(of: "[1]", with: "[1,2]")),
                        wrapped(rename.replacingOccurrences(of: "Updated.pdf", with: "../Other")),
                        wrapped(rename.replacingOccurrences(of: "Updated.pdf", with: "path/Other")),
                        wrapped(rename.replacingOccurrences(of: "false", with: "true")),
                        wrapped(rename.replacingOccurrences(of: "false", with: "0")),
                        wrapped(rename.replacingOccurrences(of: "false", with: #"false,"overwrite":true"#)),
                        wrapped(rename).replacingOccurrences(of: #""review""#, with: #""run":true,"review""#),
                        wrapped(Array(repeating: rename, count: 25).joined(separator: ","))] {
            XCTAssertThrowsError(try CopilotClient.inventoryReply(invalid), invalid)
        }
        XCTAssertThrowsError(try CopilotClient.inventoryReply(wrapped(rename), token: "Updated"))
        XCTAssertThrowsError(try CopilotClient.inventoryReply(wrapped("", message: #"Abc\u0044"#), token: "AbcD"))
        XCTAssertThrowsError(try CopilotClient.parse(#"{"action":"requestInventory","argument":"both","message":"List"}"#))
    }

    func test_Reply_CountIncludesEveryFolderAndRejectsSharedSourceIDs() throws {
        let ids = (1...250).map(String.init).joined(separator: ",")
        let copy = #"{"kind":"copy","ids":[\#(ids)],"isTarget":true,"folder":"New","name":""}"#
        let folder = #"{"kind":"createFolder","ids":[],"isTarget":true,"folder":"","name":"New"}"#
        XCTAssertThrowsError(try CopilotClient.inventoryReply(wrapped(folder + "," + copy)))
        XCTAssertThrowsError(try CopilotClient.inventoryReply(wrapped(rename + "," + copy)))
        let allowed = copy.replacingOccurrences(of: ",250]", with: "]")
        guard case .plan(let steps) = try CopilotClient.inventoryReply(wrapped(folder + "," + allowed)) else {
            return XCTFail("Missing plan")
        }
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps.last?.ids.count, 249)
    }

    func test_ChatGPT_OnlyApprovedRelativeNamesStrictReplyAndStoreOff() async throws {
        let endpoint = try CopilotEndpoint(.chatGPT, address: "")
        let result = wrapped(rename)
        let client = CopilotClient { request in
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["store"] as? Bool, false)
            XCTAssertEqual(body["stream"] as? Bool, true)
            XCTAssertEqual(request.url?.path, "/v1/responses")
            let text = try XCTUnwrap(body["text"] as? [String: Any])
            let format = try XCTUnwrap(text["format"] as? [String: Any])
            XCTAssertEqual(format["strict"] as? Bool, true)
            let input = try XCTUnwrap((body["input"] as? [[String: String]])?.first?["content"])
            XCTAssertFalse(input.contains("/private/test"))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            XCTAssertEqual(Set(payload.keys), ["question", "entries"])
            XCTAssertEqual(payload["question"] as? String, "Analyze \"this\"")
            let row = try XCTUnwrap((payload["entries"] as? [[Any]])?.first)
            XCTAssertEqual(row.count, 6)
            XCTAssertEqual(row[0] as? Int, 1)
            XCTAssertEqual(row.last as? String, "Sample.pdf")
            let item: [String: Any] = ["type": "message", "content": [["type": "output_text", "text": result]]]
            let completed: [String: Any] = ["status": "completed", "output": [item]]
            let line = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": completed])
            return Data("data: ".utf8) + line
        }
        let reply = try await client.analyze(inventory(), question: "Analyze \"this\"", fromLeft: false, german: true,
                                             endpoint: endpoint, model: "test-model", token: "demo-token")
        guard case .plan(let steps) = reply else { return XCTFail("Missing plan") }
        XCTAssertEqual(steps.first?.name, "Updated.pdf")
    }

    func test_Transport_RejectsAbsolutePathsCredentialsAndOversizedListsBeforeAnyRequest() async throws {
        let client = CopilotClient { _ in XCTFail("unexpected send"); return Data() }
        let endpoint = try CopilotEndpoint(.api, address: "https://example.invalid/v1")
        for path in ["/private/file.pdf", "../file", "my-demo-token.txt", String(repeating: "a", count: 24_000)] {
            do {
                _ = try await client.analyze(inventory(relative: path), question: "test", fromLeft: true, german: false,
                                             endpoint: endpoint, model: "test-model", token: "demo-token")
                XCTFail("Invalid path accepted")
            } catch CopilotServiceError.input {}
        }
    }
}
