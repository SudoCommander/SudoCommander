import XCTest
@testable import SudoCommander

/// Tests for `DirectoryComparator` — Quick mode (synchronous, instant) and
/// Deep mode (async, SHA-256 per file pair) — and for read errors while hashing
/// or reading the pipes of child processes.
final class DirectoryComparatorTests: XCTestCase {

    /// On the default case-insensitive APFS, "ReadMe.md" (left) and "readme.md"
    /// (right) name the same entry. Compare must pair them, not report two "only
    /// here" hits. Here they are identical (same size). DirectorySynchronizer folds
    /// case the same way.
    func test_CompareQuick_PairsCaseVariantNames() async throws {
        let vol = try TestDiskVolume.mount(format: "APFS", for: self)
        let lhs = vol.appendingPathComponent("left"), rhs = vol.appendingPathComponent("right")
        for dir in [lhs, rhs] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        _ = try writeFile("ReadMe.md", in: lhs, content: "same")
        _ = try writeFile("readme.md", in: rhs, content: "same")
        let left = try await loadItems(from: lhs)
        let right = try await loadItems(from: rhs)

        let result = DirectoryComparator().compareQuick(left: left, right: right)

        XCTAssertTrue(result.leftStatus.values.allSatisfy { $0 == .identical },
                      "case-variant pair must be matched, not 'only here'")
        XCTAssertTrue(result.rightStatus.values.allSatisfy { $0 == .identical })
    }
    private var leftDir: URL!
    private var rightDir: URL!
    private let comparator = DirectoryComparator()
    private let lister = DirectoryLister()

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
        leftDir = base.appendingPathComponent("DC-left-\(UUID().uuidString)")
        rightDir = base.appendingPathComponent("DC-right-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: leftDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rightDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: leftDir)
        try? FileManager.default.removeItem(at: rightDir)
    }

    // MARK: - Helpers

    @discardableResult
    private func writeFile(_ name: String, in dir: URL, content: String, mtime: Date? = nil) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        if let mtime {
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
        return url
    }

    private func loadItems(from dir: URL) async throws -> [FileItem] {
        try await lister.list(url: dir, showHidden: true)
    }

    // MARK: - Quick mode

    func test_LoneCaseVariantsOnSensitiveVolumesAreNotCounterparts() async throws {
        let vol = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let lhs = vol.appendingPathComponent("left"), rhs = vol.appendingPathComponent("right")
        for dir in [lhs, rhs] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        try writeFile("Foo", in: lhs, content: "same")
        try writeFile("foo", in: rhs, content: "same")
        let left = try await loadItems(from: lhs), right = try await loadItems(from: rhs)
        let deep = try await comparator.compareDeep(left: left, right: right)
        for result in [comparator.compareQuick(left: left, right: right), deep] {
            XCTAssertEqual(result.summary.onlyLeftCount, 1)
            XCTAssertEqual(result.summary.onlyRightCount, 1)
            XCTAssertEqual(result.summary.identicalCount, 0)
        }
    }

    func test_MixedOrUnknownNameRulesNeverAutoSelectACompetingSpelling() async throws {
        let sensitive = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let insensitive = try TestDiskVolume.mount(format: "APFS", for: self)
        let lhs = sensitive.appendingPathComponent("src"), rhs = insensitive.appendingPathComponent("dst")
        for dir in [lhs, rhs] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        try writeFile("foo", in: lhs, content: "new")
        try writeFile("Foo", in: rhs, content: "old")
        try writeFile("other", in: lhs, content: "unrelated")
        try writeFile("exact", in: lhs, content: "same")
        try writeFile("exact", in: rhs, content: "same")
        for extraExactName in [false, true] {
            if extraExactName { try writeFile("Foo", in: lhs, content: "another source") }
            let left = try await loadItems(from: lhs), right = try await loadItems(from: rhs)
            for (a, b) in [(left, right), (right, left)] {
                let deep = try await comparator.compareDeep(left: a, right: b)
                for result in [comparator.compareQuick(left: a, right: b), deep] {
                    for (items, statuses) in [(a, result.leftStatus), (b, result.rightStatus)] {
                        for item in items where item.name.lowercased() == "foo" {
                            XCTAssertEqual(statuses[item.id], .unverified)
                        }
                    }
                    XCTAssertEqual(result.summary.unverifiedCount, extraExactName ? 2 : 1)
                    XCTAssertEqual(result.summary.identicalCount, 1)
                    XCTAssertEqual(result.summary.onlyLeftCount + result.summary.onlyRightCount, 1)
                }
            }
        }
        func unknown(_ name: String) -> FileItem {
            let url = URL(string: "virtual://listing/" + name)!
            return FileItem(id: url.absoluteString, url: url, name: name, displayName: name, kind: .regularFile, size: 1,
                            modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
        }
        let a = unknown("Foo"), b = unknown("foo")
        let result = comparator.compareQuick(left: [a], right: [b])
        XCTAssertEqual(result.leftStatus[a.id], .unverified)
        XCTAssertEqual(result.rightStatus[b.id], .unverified)
        XCTAssertEqual(result.summary.unverifiedCount, 1)
        let sourceItems = try await loadItems(from: lhs).filter { $0.name.lowercased() == "foo" }
        for (otherRoot, expected) in [(lhs, CompareStatus.onlyHere), (rhs, .unverified)] {
            let empty = comparator.compareQuick(left: [], right: sourceItems, folders: (otherRoot, lhs))
            XCTAssertEqual(Set(empty.rightStatus.values.map { $0 == expected }), [true])
            XCTAssertEqual(empty.summary.unverifiedCount, expected == .unverified ? 2 : 0)
        }
    }

    func test_PanelComparisonDoesNotCreditUnreadableLinksOrFailedHashesAndKeepsGoodPairs() async throws {
        for dir in [leftDir!, rightDir!] {
            try writeFile("good", in: dir, content: "same")
            try writeFile("gone-file", in: dir, content: "same")
            try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("gone-link").path, withDestinationPath: "good")
        }
        let left = try await loadItems(from: leftDir), right = try await loadItems(from: rightDir)
        try FileManager.default.removeItem(at: rightDir.appendingPathComponent("gone-file"))
        try FileManager.default.removeItem(at: rightDir.appendingPathComponent("gone-link"))
        let quick = comparator.compareQuick(left: left, right: right)
        XCTAssertEqual(quick.summary.identicalCount, 2, "a missing link is not verified; quick does not open regular files")
        let deep = try await comparator.compareDeep(left: left, right: right)
        XCTAssertEqual(deep.summary.identicalCount, 1)
        XCTAssertEqual(deep.summary.differentCount, 0)
        XCTAssertTrue(deep.summary.localizedSummary.contains(String(localized: "\(1) files with matching content")))
        XCTAssertTrue(deep.summary.localizedSummary.contains(String(localized: "\(2) not verified")))
        for (items, statuses) in [(left, deep.leftStatus), (right, deep.rightStatus)] {
            for item in items where item.name.hasPrefix("gone-") {
                let status = try XCTUnwrap(statuses[item.id])
                XCTAssertNotEqual(status, .identical)
                XCTAssertFalse(status.isDifference, "not an actionable difference")
            }
        }
    }

    func test_ComparableLinksDistinguishTargetBytesRatherThanUnicodeEquivalence() async throws {
        let lhs = leftDir.appendingPathComponent("ptr"), rhs = rightDir.appendingPathComponent("ptr")
        let first = "\u{e9}/e\u{301}", second = "e\u{301}/\u{e9}"
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(Array(first.utf8), Array(second.utf8))
        XCTAssertEqual(symlink(first, lhs.path), 0)
        XCTAssertEqual(symlink(second, rhs.path), 0)
        let left = try await loadItems(from: leftDir), right = try await loadItems(from: rightDir)
        let quick = comparator.compareQuick(left: left, right: right)
        XCTAssertEqual(quick.summary.differentCount, 1)
        let plan = try await DirectorySynchronizer.makePlan(left: leftDir, right: rightDir, scope: .both, mode: .quick)
        XCTAssertEqual(plan.entries.map(\.relativePath), ["ptr"])
    }

    func test_CaseSensitiveSiblingsUseTheSameExactOneToOnePairsForQuickAndHash() async throws {
        let volume = try TestDiskVolume.mount(format: "Case-sensitive APFS", for: self)
        let lhs = volume.appendingPathComponent("left"), rhs = volume.appendingPathComponent("right")
        for folder in [lhs, rhs] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try writeFile("Makefile", in: folder, content: folder == lhs ? "AAAA" : "BBBB")
            try writeFile("makefile", in: folder, content: "ok")
        }
        let left = try await loadItems(from: lhs), right = try await loadItems(from: rhs)
        for listing in [right, Array(right.reversed())] {
            let quick = comparator.compareQuick(left: left, right: listing)
            XCTAssertEqual(quick.summary.identicalCount, 2)
            let deep = try await comparator.compareDeep(left: left, right: listing)
            XCTAssertEqual(deep.summary.identicalCount, 1)
            XCTAssertEqual(deep.summary.differentCount, 1)
            for (items, statuses) in [(left, deep.leftStatus), (listing, deep.rightStatus)] {
                for item in items where !item.isParentEntry {
                    XCTAssertEqual(statuses[item.id], item.name == "Makefile" ? .differentContent : .identical)
                }
            }
        }
        let single = right.filter { $0.name == "Makefile" }
        let unpaired = try await comparator.compareDeep(left: left, right: single)
        XCTAssertEqual(unpaired.leftStatus[left.first { $0.name == "makefile" }!.id], .onlyHere)
        XCTAssertEqual(unpaired.summary.onlyLeftCount, 1)
        try FileManager.default.moveItem(at: rhs.appendingPathComponent("Makefile"), to: rhs.appendingPathComponent("MaKeFiLe"))
        let ambiguous = try await loadItems(from: rhs).filter { $0.name == "MaKeFiLe" }
        let result = try await comparator.compareDeep(left: left, right: ambiguous)
        XCTAssertEqual(result.summary.onlyLeftCount, 2)
        XCTAssertEqual(result.summary.onlyRightCount, 1)
        XCTAssertEqual(result.summary.identicalCount, 0)
    }

    func test_Quick_IdenticalFiles_MarkedIdentical() async throws {
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        try writeFile("a.txt", in: leftDir, content: "same", mtime: mtime)
        try writeFile("a.txt", in: rightDir, content: "same", mtime: mtime)

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let result = comparator.compareQuick(left: left, right: right)

        let leftA = left.first { $0.name == "a.txt" }!
        let rightA = right.first { $0.name == "a.txt" }!
        XCTAssertEqual(result.leftStatus[leftA.id], .identical)
        XCTAssertEqual(result.rightStatus[rightA.id], .identical)
        XCTAssertEqual(result.summary.identicalCount, 1)
        XCTAssertEqual(result.summary.differentCount, 0)
    }

    func test_Quick_DifferentSize_MarkedDifferent() async throws {
        try writeFile("b.txt", in: leftDir, content: "short")
        try writeFile("b.txt", in: rightDir, content: "much longer content")

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let result = comparator.compareQuick(left: left, right: right)

        let leftB = left.first { $0.name == "b.txt" }!
        XCTAssertEqual(result.leftStatus[leftB.id], .differentContent)
        XCTAssertEqual(result.summary.differentCount, 1)
    }

    func test_Quick_OnlyLeft_MarkedOnlyHere() async throws {
        try writeFile("orphan.txt", in: leftDir, content: "lonely")

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let result = comparator.compareQuick(left: left, right: right)

        let orphan = left.first { $0.name == "orphan.txt" }!
        XCTAssertEqual(result.leftStatus[orphan.id], .onlyHere)
        XCTAssertEqual(result.summary.onlyLeftCount, 1)
        XCTAssertEqual(result.summary.onlyRightCount, 0)
    }

    func test_Quick_OnlyRight_MarkedOnlyHere() async throws {
        try writeFile("right-only.txt", in: rightDir, content: "right")

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let result = comparator.compareQuick(left: left, right: right)

        let item = right.first { $0.name == "right-only.txt" }!
        XCTAssertEqual(result.rightStatus[item.id], .onlyHere)
        XCTAssertEqual(result.summary.onlyRightCount, 1)
    }

    /// Quick ignores the modification date: same size → identical, however far the
    /// dates differ. `cp` sets a new date, and APFS stores sub-second dates. A date
    /// check would therefore flag most copied pairs as different. The panel
    /// comparison keeps this rule on purpose; the sync quick mode compares the date
    /// (ADR 0019).
    func test_Quick_SameSize_DifferentMtime_StillIdentical_v0_6_44() async throws {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_100_000)
        try writeFile("c.txt", in: leftDir, content: "same-size", mtime: older)
        try writeFile("c.txt", in: rightDir, content: "same-size", mtime: newer)

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let result = comparator.compareQuick(left: left, right: right)

        let leftC = left.first { $0.name == "c.txt" }!
        let rightC = right.first { $0.name == "c.txt" }!
        XCTAssertEqual(result.leftStatus[leftC.id], .identical)
        XCTAssertEqual(result.rightStatus[rightC.id], .identical)
        XCTAssertEqual(result.summary.identicalCount, 1)
        XCTAssertEqual(result.summary.differentCount, 0)
    }

    func test_Quick_MixedScenario() async throws {
        try writeFile("identical.txt", in: leftDir, content: "x", mtime: Date(timeIntervalSince1970: 1_700_000_000))
        try writeFile("identical.txt", in: rightDir, content: "x", mtime: Date(timeIntervalSince1970: 1_700_000_000))
        try writeFile("differ.txt", in: leftDir, content: "left")
        try writeFile("differ.txt", in: rightDir, content: "right")
        try writeFile("only-left.txt", in: leftDir, content: "a")
        try writeFile("only-right.txt", in: rightDir, content: "b")

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let result = comparator.compareQuick(left: left, right: right)

        XCTAssertEqual(result.summary.identicalCount, 1)
        XCTAssertEqual(result.summary.differentCount, 1)
        XCTAssertEqual(result.summary.onlyLeftCount, 1)
        XCTAssertEqual(result.summary.onlyRightCount, 1)
        XCTAssertEqual(result.summary.hasAnyDifference, true)
    }

    // MARK: - Summary

    func test_Summary_LocalizedString_HasAllParts() {
        let summary = CompareSummary(onlyLeftCount: 3, onlyRightCount: 5, differentCount: 2, identicalCount: 47)
        let text = summary.localizedSummary
        XCTAssertTrue(text.contains(String(localized: "\(3) only on left")))
        XCTAssertTrue(text.contains(String(localized: "\(5) only on right")))
        XCTAssertTrue(text.contains(String(localized: "\(2) different")))
        XCTAssertTrue(text.contains(String(localized: "\(47) matches by name and size")))
    }

    func test_Summary_LocalizedString_EmptyCase() {
        let summary = CompareSummary(onlyLeftCount: 0, onlyRightCount: 0, differentCount: 0, identicalCount: 0)
        XCTAssertEqual(summary.localizedSummary, String(localized: "Compared · no items"))
    }

    // MARK: - Robustness fixes

    /// A recursive search lists matches from several subfolders with the same name.
    /// Compare must not crash on them: `Dictionary(uniqueKeysWithValues:)` traps on
    /// duplicate keys.
    func test_Quick_DuplicateNames_DoesNotCrash() async throws {
        let dupA = FileItem(
            id: "/path/a/dup.txt", url: URL(fileURLWithPath: "/path/a/dup.txt"),
            name: "dup.txt", displayName: "dup.txt",
            kind: .regularFile, size: 10, modificationDate: Date(timeIntervalSince1970: 1000),
            typeDescription: "", isHidden: false, isDirectoryLike: false
        )
        let dupB = FileItem(
            id: "/path/b/dup.txt", url: URL(fileURLWithPath: "/path/b/dup.txt"),
            name: "dup.txt", displayName: "dup.txt",
            kind: .regularFile, size: 20, modificationDate: Date(timeIntervalSince1970: 2000),
            typeDescription: "", isHidden: false, isDirectoryLike: false
        )
        let result = DirectoryComparator().compareQuick(left: [dupA, dupB], right: [])
        // Different IDs: both count as "only here".
        XCTAssertEqual(result.summary.onlyLeftCount, 2)
    }

    /// `quickPair`: a file and a folder with the same size and date are never
    /// identical. Otherwise a 4 KB file would match a 4 KB folder entry.
    func test_Quick_DifferentKinds_AlwaysDifferent() async throws {
        let now = Date(timeIntervalSince1970: 1000)
        let fileItem = FileItem(
            id: "/A/x", url: URL(fileURLWithPath: "/A/x"),
            name: "x", displayName: "x",
            kind: .regularFile, size: 4096, modificationDate: now,
            typeDescription: "", isHidden: false, isDirectoryLike: false
        )
        let dirItem = FileItem(
            id: "/B/x", url: URL(fileURLWithPath: "/B/x"),
            name: "x", displayName: "x",
            kind: .directory, size: 4096, modificationDate: now,
            typeDescription: "", isHidden: false, isDirectoryLike: true
        )
        let result = DirectoryComparator().compareQuick(left: [fileItem], right: [dirItem])
        XCTAssertEqual(result.leftStatus[fileItem.id], .differentContent)
        XCTAssertEqual(result.rightStatus[dirItem.id], .differentContent)
    }

    // MARK: - Deep mode

    /// Two files with the same size and date but different content. Quick marks
    /// them identical; Deep must report `differentContent`.
    func test_Deep_SameSizeDifferentContent_DetectedByHash() async throws {
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        try writeFile("trick.bin", in: leftDir, content: "AAAAAAAAAA", mtime: mtime)   // 10 bytes 'A'
        try writeFile("trick.bin", in: rightDir, content: "BBBBBBBBBB", mtime: mtime)  // 10 bytes 'B'

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)

        let quickResult = comparator.compareQuick(left: left, right: right)
        let leftTrick = left.first { $0.name == "trick.bin" }!
        XCTAssertEqual(quickResult.leftStatus[leftTrick.id], .identical,
                       "quick mode cannot check content — test setup sanity check")

        let deepResult = try await comparator.compareDeep(left: left, right: right)
        XCTAssertEqual(deepResult.leftStatus[leftTrick.id], .differentContent)
        XCTAssertEqual(deepResult.summary.differentCount, 1)
        XCTAssertEqual(deepResult.summary.identicalCount, 0)
    }

    func test_Deep_TrulyIdentical_StaysIdentical() async throws {
        try writeFile("real-same.txt", in: leftDir, content: "hello")
        try writeFile("real-same.txt", in: rightDir, content: "hello")

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)
        let deepResult = try await comparator.compareDeep(left: left, right: right)

        let item = left.first { $0.name == "real-same.txt" }!
        XCTAssertEqual(deepResult.leftStatus[item.id], .identical)
    }

    /// Same bytes, different dates: Quick marks the pair identical by size, and
    /// Deep confirms it by hash.
    func test_Deep_SameSize_DifferentMtime_DeepStillsIdentical_v0_6_44() async throws {
        try writeFile("oldernewer.txt", in: leftDir, content: "same-bytes", mtime: Date(timeIntervalSince1970: 1_700_000_000))
        try writeFile("oldernewer.txt", in: rightDir, content: "same-bytes", mtime: Date(timeIntervalSince1970: 1_700_100_000))

        let left = try await loadItems(from: leftDir)
        let right = try await loadItems(from: rightDir)

        let quickResult = comparator.compareQuick(left: left, right: right)
        let item = left.first { $0.name == "oldernewer.txt" }!
        XCTAssertEqual(quickResult.leftStatus[item.id], .identical,
                       "Quick: same size → identical, mtime ignored")

        let deepResult = try await comparator.compareDeep(left: left, right: right)
        XCTAssertEqual(deepResult.leftStatus[item.id], .identical,
                       "Deep: byte-identical → stays identical")
    }

    // MARK: - Read errors (legacy FileHandle reads raise uncatchable exceptions)

    /// A handle whose reads fail: read(2) on a folder returns EISDIR.
    private func failingReadHandle() -> FileHandle {
        let descriptor = open(leftDir.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// A read error while hashing (an unplugged drive, a dropped SMB connection) reaches
    /// the caller as an error. `readData(ofLength:)` raised an Objective-C exception
    /// instead, which no Swift `catch` stops: the app crashed.
    func test_SHA256_ReadError_ThrowsInsteadOfCrashing() throws {
        XCTAssertThrowsError(try DirectoryComparator.sha256(reading: failingReadHandle()))
    }

    /// The same for the pipes of child processes (tar, gunzip, ssh, scp).
    /// `readDataToEndOfFile()` raised the same uncatchable exception there.
    func test_ReadPipeToEnd_ReadError_ThrowsInsteadOfCrashing() throws {
        XCTAssertThrowsError(try failingReadHandle().readPipeToEnd())
    }

    func test_ReadPipeToEnd_WriterCloses_ReturnsEverything() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data("listing".utf8))
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(try pipe.fileHandleForReading.readPipeToEnd(), Data("listing".utf8))

        let silent = Pipe()
        try silent.fileHandleForWriting.close()
        XCTAssertEqual(try silent.fileHandleForReading.readPipeToEnd(), Data(), "no output reads as empty")
    }

    func test_Quick_SymlinksWithDifferentTargetsOfSameLength_AreDifferent() throws {
        let linkA = leftDir.appendingPathComponent("ptr")
        let linkB = rightDir.appendingPathComponent("ptr")
        try FileManager.default.createSymbolicLink(atPath: linkA.path, withDestinationPath: "/tmp/aaa")
        try FileManager.default.createSymbolicLink(atPath: linkB.path, withDestinationPath: "/tmp/bbb")
        let itemA = FileItem(id: linkA.path, url: linkA, name: "ptr", displayName: "ptr",
                             kind: .symbolicLink, size: 8, modificationDate: nil,
                             typeDescription: "Alias", isHidden: false, isDirectoryLike: false)
        let itemB = FileItem(id: linkB.path, url: linkB, name: "ptr", displayName: "ptr",
                             kind: .symbolicLink, size: 8, modificationDate: nil,
                             typeDescription: "Alias", isHidden: false, isDirectoryLike: false)
        let result = comparator.compareQuick(left: [itemA], right: [itemB])
        XCTAssertEqual(result.leftStatus[itemA.id], .differentContent)
        XCTAssertEqual(result.rightStatus[itemB.id], .differentContent)
    }

    func test_Deep_NonFileURLs_AreNotHashedAgainstLocalDisk() async throws {
        let local = try writeFile("hosts", in: leftDir, content: "local content")
        let leftItem = FileItem(id: local.path, url: local, name: "hosts", displayName: "hosts",
                                kind: .regularFile, size: 13, modificationDate: nil,
                                typeDescription: "", isHidden: false, isDirectoryLike: false)
        let remoteURL = URL(string: "sftp://prod.example\(local.path)")!
        let remoteItem = FileItem(id: remoteURL.absoluteString, url: remoteURL, name: "hosts", displayName: "hosts",
                                  kind: .regularFile, size: 13, modificationDate: nil,
                                  typeDescription: "", isHidden: false, isDirectoryLike: false)
        // compareDeep must never open remoteURL.path via FileHandle as if it were local.
        let result = try await comparator.compareDeep(left: [leftItem], right: [remoteItem])
        XCTAssertEqual(result.mode, .deep)
        XCTAssertEqual(result.leftStatus[leftItem.id], .unverified)
        XCTAssertEqual(result.rightStatus[remoteItem.id], .unverified)
    }
}
