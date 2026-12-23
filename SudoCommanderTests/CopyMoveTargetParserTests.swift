import XCTest
@testable import SudoCommander

/// Tests for the pure destination-path parse logic of the copy/move dialog.
final class CopyMoveTargetParserTests: XCTestCase {

    func test_Single_UnchangedName() {
        let r = CopyMoveTargetParser.parse(input: "/Target/a.txt", isSingle: true, originalName: "a.txt")
        XCTAssertEqual(r?.dirPath, "/Target")
        XCTAssertEqual(r?.singleName, "a.txt")
    }

    func test_Single_RenamedOnCopy() {
        let r = CopyMoveTargetParser.parse(input: "/Target/b.txt", isSingle: true, originalName: "a.txt")
        XCTAssertEqual(r?.dirPath, "/Target")
        XCTAssertEqual(r?.singleName, "b.txt")
    }

    func test_Single_TrailingSlash_KeepsOriginalName() {
        let r = CopyMoveTargetParser.parse(input: "/Target/", isSingle: true, originalName: "a.txt")
        XCTAssertEqual(r?.singleName, "a.txt")
    }

    func test_Multiple_WildcardStripped() {
        let r = CopyMoveTargetParser.parse(input: "/Target/*.*", isSingle: false, originalName: nil)
        XCTAssertEqual(r?.dirPath, "/Target")
        XCTAssertNil(r?.singleName)
    }

    func test_Multiple_PlainDir() {
        let r = CopyMoveTargetParser.parse(input: "/Target/Subfolder", isSingle: false, originalName: nil)
        XCTAssertEqual(r?.dirPath, "/Target/Subfolder")
        XCTAssertNil(r?.singleName)
    }

    func test_Empty_ReturnsNil() {
        XCTAssertNil(CopyMoveTargetParser.parse(input: "   ", isSingle: true, originalName: "a.txt"))
        XCTAssertNil(CopyMoveTargetParser.parse(input: "", isSingle: false, originalName: nil))
    }
}
