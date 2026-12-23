import XCTest
@testable import SudoCommander

/// Destination decisions of the F5/F6 dialog, with an injected file-system probe:
/// relative folders, missing folders below a file, and the folders a creation adds.
final class CopyMoveDestinationPlannerTests: XCTestCase {
    private typealias Planner = CopyMoveDestinationPlanner

    func test_LinkToPackageDoesNotSilentlyRedirectAFileIntoTheBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent("Fixture.app")
        let ordinary = root.appendingPathComponent("ordinary")
        try fm.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: ordinary, withIntermediateDirectories: false)
        let packageLink = root.appendingPathComponent("bundle-link")
        let folderLink = root.appendingPathComponent("folder-link")
        try fm.createSymbolicLink(at: packageLink, withDestinationURL: bundle)
        try fm.createSymbolicLink(at: folderLink, withDestinationURL: ordinary)
        XCTAssertEqual(Planner.fileSystemProbe(packageLink.path), .package)
        let result = Planner.decide(dirPath: root.path, singleName: "bundle-link", defaultDirPath: root.path,
                                    singleSource: .init(name: "notes.txt", isDirectory: false), folderSources: [],
                                    probe: Planner.fileSystemProbe)
        XCTAssertEqual(result, .proceed(dirPath: root.path, singleName: "bundle-link", createDirectory: false))
        XCTAssertEqual(Planner.fileSystemProbe(folderLink.path), .directory)
        XCTAssertEqual(Planner.fileSystemProbe(bundle.path), .package)
    }

    func test_DanglingAncestorIsNotOfferedForFolderCreation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let link = root.appendingPathComponent("unavailable")
        try fm.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("absent"))
        XCTAssertEqual(Planner.fileSystemProbe(link.path), .file)
        XCTAssertEqual(decide(link.appendingPathComponent("sub").path, probe: Planner.fileSystemProbe),
                       .destinationIsFile(path: link.path))
        XCTAssertEqual(Planner.fileSystemProbe(root.appendingPathComponent("new").path), .missing)
    }

    /// A probe over fixed sets of paths: directories, files, everything else missing.
    private func probe(directories: Set<String>, files: Set<String> = []) -> (String) -> Planner.Probe {
        { path in directories.contains(path) ? .directory : files.contains(path) ? .file : .missing }
    }

    private func decide(_ dir: String, name: String? = "a.txt", defaultDir: String = "/base/dest",
                        probe: (String) -> Planner.Probe) -> Planner.Decision {
        Planner.decide(dirPath: dir, singleName: name, defaultDirPath: defaultDir,
                       singleSource: name.map { Planner.SingleSource(name: $0, isDirectory: false) },
                       folderSources: [], probe: probe)
    }

    /// A relative folder ("relx", "../other/newA") counts from the destination folder
    /// the dialog offered, not from the process's working directory.
    func test_RelativeFolder_ResolvesAgainstTheDestinationFolder() {
        let fileSystem = probe(directories: ["/", "/base", "/base/dest", "/base/other"])
        XCTAssertEqual(decide("relx", probe: fileSystem),
                       .proceed(dirPath: "/base/dest/relx", singleName: "a.txt", createDirectory: true))
        XCTAssertEqual(decide("../other/newA", probe: fileSystem),
                       .proceed(dirPath: "/base/other/newA", singleName: "a.txt", createDirectory: true))
        XCTAssertEqual(decide("../other", probe: fileSystem),
                       .proceed(dirPath: "/base/other", singleName: "a.txt", createDirectory: false))
        XCTAssertEqual(decide("/abs/dir", probe: fileSystem),
                       .proceed(dirPath: "/abs/dir", singleName: "a.txt", createDirectory: true))
        XCTAssertEqual(decide("", probe: fileSystem),
                       .proceed(dirPath: "/base/dest", singleName: "a.txt", createDirectory: false))
    }

    /// A folder below a file is refused up front, with the file's path. It is not
    /// offered for creation, where mkdir would fail.
    func test_MissingFolderBelowAFile_IsRefusedWithTheFilesPath() {
        let fileSystem = probe(directories: ["/", "/base", "/base/dest"], files: ["/base/dest/alpha.txt"])
        XCTAssertEqual(decide("/base/dest/alpha.txt/sub", probe: fileSystem),
                       .destinationIsFile(path: "/base/dest/alpha.txt"))
        XCTAssertEqual(decide("/base/dest/alpha.txt/sub/deeper", probe: fileSystem),
                       .destinationIsFile(path: "/base/dest/alpha.txt"))
        XCTAssertEqual(decide("/base/dest/alpha.txt", probe: fileSystem),
                       .destinationIsFile(path: "/base/dest/alpha.txt"))
    }

    /// The confirm dialog names every folder a creation adds ("p/q/r").
    func test_MissingSubpath_NamesEveryFolderToCreate() {
        let fileSystem = probe(directories: ["/", "/base", "/base/dest"])
        XCTAssertEqual(Planner.missingSubpath(of: "/base/dest/p/q/r", probe: fileSystem), "p/q/r")
        XCTAssertEqual(Planner.missingSubpath(of: "/base/dest/new", probe: fileSystem), "new")
        XCTAssertEqual(Planner.nearestExistingAncestor(of: "/base/dest/p/q", probe: fileSystem), "/base/dest")
        XCTAssertEqual(Planner.nearestExistingAncestor(of: "/nowhere/x/y", probe: fileSystem), "/")
        XCTAssertEqual(Planner.missingSubpath(of: "/nowhere/x", probe: fileSystem), "nowhere/x")
    }

    func test_FileSystemProbe_ReportsDirectoriesFilesAndMissingPaths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("planner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("f.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(Planner.fileSystemProbe(root.path), .directory)
        XCTAssertEqual(Planner.fileSystemProbe(file.path), .file)
        XCTAssertEqual(Planner.fileSystemProbe(root.appendingPathComponent("missing").path), .missing)
    }

    /// Copying or moving a macOS package (.app, .xcodeproj, …) onto an existing package
    /// of the same name must keep the target path intact so the conflict dialog runs,
    /// rather than silently nesting MyApp.app inside MyApp.app/MyApp.app.
    func test_PackageSource_OntoExistingPackage_DoesNotNestInsideBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("planner-pkg-\(UUID().uuidString)")
        let srcApp = root.appendingPathComponent("source/MyApp.app", isDirectory: true)
        let dstDir = root.appendingPathComponent("Applications", isDirectory: true)
        let dstApp = dstDir.appendingPathComponent("MyApp.app", isDirectory: true)
        try FileManager.default.createDirectory(at: srcApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let packageItem = FileItem(
            id: srcApp.path, url: srcApp, name: "MyApp.app", displayName: "MyApp",
            kind: .package, size: nil, modificationDate: nil, typeDescription: "Application",
            isHidden: false, isDirectoryLike: false)
        XCTAssertTrue(packageItem.isDirectoryOnDisk)
        XCTAssertEqual(Planner.fileSystemProbe(dstApp.path), .package)

        let decision = Planner.decide(
            dirPath: dstDir.path,
            singleName: "MyApp.app",
            defaultDirPath: dstDir.path,
            singleSource: Planner.SingleSource(name: packageItem.name, isDirectory: packageItem.isDirectoryOnDisk),
            folderSources: [Planner.FolderSource(name: packageItem.name, standardizedPath: srcApp.standardizedFileURL.path)],
            probe: Planner.fileSystemProbe,
            canonicalize: { FileOperationService.canonicalPath(for: URL(fileURLWithPath: $0)) })
        XCTAssertEqual(decision, .proceed(dirPath: dstDir.standardizedFileURL.path,
                                          singleName: "MyApp.app", createDirectory: false))

        // A regular file named MyApp.app must not silently redirect inside the existing .app bundle either.
        let fileOntoPackage = Planner.decide(
            dirPath: dstDir.path,
            singleName: "MyApp.app",
            defaultDirPath: dstDir.path,
            singleSource: Planner.SingleSource(name: "MyApp.app", isDirectory: false),
            folderSources: [],
            probe: Planner.fileSystemProbe)
        XCTAssertEqual(fileOntoPackage, .proceed(dirPath: dstDir.standardizedFileURL.path,
                                                 singleName: "MyApp.app", createDirectory: false))

        // Explicitly targeting a package as the destination folder (e.g. opened via Go to Folder) remains allowed.
        let explicitIntoPackage = Planner.decide(
            dirPath: dstApp.path,
            singleName: "icon.icns",
            defaultDirPath: dstApp.path,
            singleSource: Planner.SingleSource(name: "icon.icns", isDirectory: false),
            folderSources: [],
            probe: Planner.fileSystemProbe)
        XCTAssertEqual(explicitIntoPackage, .proceed(dirPath: dstApp.standardizedFileURL.path,
                                                     singleName: "icon.icns", createDirectory: false))

        // Copying a package into its own subtree is rejected as self-nesting.
        let selfNest = Planner.decide(
            dirPath: srcApp.appendingPathComponent("Contents/NewDir").path,
            singleName: "MyApp.app",
            defaultDirPath: dstDir.path,
            singleSource: Planner.SingleSource(name: packageItem.name, isDirectory: packageItem.isDirectoryOnDisk),
            folderSources: [Planner.FolderSource(name: packageItem.name, standardizedPath: srcApp.standardizedFileURL.path)],
            probe: Planner.fileSystemProbe,
            canonicalize: { FileOperationService.canonicalPath(for: URL(fileURLWithPath: $0)) })
        XCTAssertEqual(selfNest, .selfNesting(sourceName: "MyApp.app"))
    }

    func test_SelfNesting_ThroughSymlinkAndCaseMismatch_IsRejectedBeforeMkdir() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("planner-canon-\(UUID().uuidString)")
        let project = root.appendingPathComponent("Project", isDirectory: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let folderSource = Planner.FolderSource(name: "Project", standardizedPath: project.standardizedFileURL.path)
        let canonicalize: (String) -> String = { FileOperationService.canonicalPath(for: URL(fileURLWithPath: $0)) }

        let viaLink = Planner.decide(
            dirPath: link.appendingPathComponent("newSub").path,
            singleName: "Copy",
            defaultDirPath: root.path,
            singleSource: Planner.SingleSource(name: "Project", isDirectory: true),
            folderSources: [folderSource],
            probe: Planner.fileSystemProbe,
            canonicalize: canonicalize)
        XCTAssertEqual(viaLink, .selfNesting(sourceName: "Project"))

        let lowerProject = root.appendingPathComponent("project", isDirectory: true)
        if FileManager.default.fileExists(atPath: lowerProject.path) {
            let viaCase = Planner.decide(
                dirPath: lowerProject.appendingPathComponent("newSub").path,
                singleName: "Copy",
                defaultDirPath: root.path,
                singleSource: Planner.SingleSource(name: "Project", isDirectory: true),
                folderSources: [folderSource],
                probe: Planner.fileSystemProbe,
                canonicalize: canonicalize)
            XCTAssertEqual(viaCase, .selfNesting(sourceName: "Project"))
        }
    }
}
