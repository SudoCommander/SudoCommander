import XCTest
@testable import SudoCommander

/// Extracting a single ".gz" file never writes under the final name before the
/// data is complete, and never replaces a file that appears there meanwhile.
final class GzipExtractionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("gzip-extraction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    /// `notes.txt.gz` holding "gzip me"; gzip removes the original.
    private func makeArchive() throws -> URL {
        let file = directory.appendingPathComponent("notes.txt")
        try Data("gzip me".utf8).write(to: file)
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = [file.path]
        try gzip.run()
        gzip.waitUntilExit()
        XCTAssertEqual(gzip.terminationStatus, 0)
        return directory.appendingPathComponent("notes.txt.gz")
    }

    /// The decompressed file is written under a hidden temporary name and gets
    /// its final name with an exclusive rename. A file that another program
    /// creates there while gunzip runs is kept, and no temporary file stays behind.
    func test_Extract_KeepsAFileCreatedMeanwhile_AndLeavesNoTemporaryFile() async throws {
        let archive = try makeArchive()
        let destination = directory.appendingPathComponent("notes.txt")
        var namesBeforePublish: [String] = []

        do {
            try await ArchiveService.extract(archive: archive, to: destination) {
                namesBeforePublish = try self.names()
                try Data("created meanwhile".utf8).write(to: destination)
            }
            XCTFail("a destination created meanwhile must fail the extraction")
        } catch let error as ArchiveError {
            XCTAssertEqual(error.message, String(localized: "Destination file already exists: \("notes.txt")"))
        }

        XCTAssertFalse(namesBeforePublish.contains("notes.txt"),
                       "nothing is written under the final name before the publish: \(namesBeforePublish)")
        XCTAssertEqual(namesBeforePublish.count, 2, "the archive and one temporary file: \(namesBeforePublish)")
        XCTAssertEqual(try Data(contentsOf: destination), Data("created meanwhile".utf8), "the other file is kept")
        XCTAssertEqual(try names(), ["notes.txt", "notes.txt.gz"], "no temporary file stays behind")
    }

    func test_Extract_WritesTheFile_AndAFailureLeavesNothingBehind() async throws {
        let archive = try makeArchive()
        try await ArchiveService.extract(archive: archive, to: directory.appendingPathComponent("notes.txt"))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("notes.txt")), Data("gzip me".utf8))

        let broken = directory.appendingPathComponent("broken.gz")
        try Data("not gzip".utf8).write(to: broken)
        do {
            try await ArchiveService.extract(archive: broken, to: directory.appendingPathComponent("broken"))
            XCTFail("a malformed gzip must fail")
        } catch is ArchiveError {}
        XCTAssertEqual(try names(), ["broken.gz", "notes.txt", "notes.txt.gz"])
    }
}
