import XCTest
@testable import SudoCommander

/// Real stat/realpath and publication in the same disposable fixture as ordinary uploads.
extension RemoteUploadSafetyTests {
    private func selectedURL(_ file: URL) throws -> URL {
        try XCTUnwrap(RemoteLocation.url(host: endpoint, path: file.path))
    }

    func test_Editor_SavesThroughLinkToOriginalRegularFile_AndRebindsForAnotherSave() async throws {
        let root = try fixture()
        let target = try file(root, "files/name with ' and newline\n", "before")
        let edited = try file(root, "local/edit.txt", "after")
        let link = root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "files/" + target.lastPathComponent)
        let service = makeService(FixtureTransport(root: root))
        let binding = try await service.editorBinding(at: selectedURL(link))
        XCTAssertEqual(binding.kind, .link)
        XCTAssertEqual(try binding.downloadItem().name, target.lastPathComponent)
        let saved = try await service.saveEditedFile(edited, binding: binding)
        XCTAssertTrue(saved.warnings.isEmpty, "\(saved.warnings)")
        let next = try XCTUnwrap(saved.next)
        XCTAssertNotEqual(next.target.publishedIdentity, binding.target.publishedIdentity)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "after")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "files/" + target.lastPathComponent)
        try Data("second save".utf8).write(to: edited)
        let second = try await service.saveEditedFile(edited, binding: next)
        XCTAssertNotNil(second.next)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "second save")
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "second save")
    }

    func test_Editor_ChangedLinkOrReplacedRegularFileIsRefusedBeforeAnyTransfer() async throws {
        let root = try fixture()
        let original = try file(root, "original", "keep original"), other = try file(root, "other", "keep other")
        let source = try file(root, "local", "must not publish")
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let transport = FixtureTransport(root: root, afterTransfer: { XCTFail("must reject before any SCP upload") })
        let service = makeService(transport)
        for selected in [link, original] {
            let bound = try await service.editorBinding(at: selectedURL(selected))
            if selected == link {
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
            } else {
                try Data("separately replaced".utf8).write(to: original, options: .atomic)
            }
            let callsBefore = await transport.calls
            do {
                _ = try await service.saveEditedFile(source, binding: bound)
                XCTFail("must not upload")
            } catch is RemoteEditorBinding.Invalidated { }
            let callsAfter = await transport.calls
            XCTAssertEqual(callsAfter - callsBefore, 1, "only the read-only identity check is allowed")
            XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "keep other")
        }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "separately replaced")
    }

    func test_Editor_RetargetingDuringStagingDoesNotPublishOrLeaveTemporaryEntries() async throws {
        let root = try fixture()
        let original = try file(root, "original", "before"), other = try file(root, "other", "other")
        let edited = try file(root, "local", "after")
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let service = makeService(FixtureTransport(root: root, afterTransfer: {
            try FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        }))
        let binding = try await service.editorBinding(at: selectedURL(link))
        do {
            _ = try await service.saveEditedFile(edited, binding: binding)
            XCTFail("must stop before publication")
        } catch is RemoteEditorBinding.Invalidated { }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "before")
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "other")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["original", "other", "local", "alias"])
    }

    func test_Editor_AcknowledgedSaveWithoutSuccessorStillSucceedsButCannotWriteAgain() async throws {
        let root = try fixture()
        let original = try file(root, "original", "before"), other = try file(root, "other", "unrelated")
        let edited = try file(root, "local", "after"), link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let transport = FixtureTransport(root: root)
        let service = RemoteFileService(commandRunner: { try await transport.run($0, $1) },
                                        renameRunner: { _, source, target, replacing in
            let result = await transport.rename(source: source, destination: target, replacing: replacing)
            if result == .committed {
                do {
                    try FileManager.default.removeItem(at: link)
                    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
                } catch { XCTFail("fixture retarget failed: \(error)") }
            }
            return result
        })
        let bound = try await service.editorBinding(at: selectedURL(link))
        let receipt = try await service.saveEditedFile(edited, binding: bound)
        XCTAssertNil(receipt.next)
        XCTAssertFalse(receipt.warnings.isEmpty)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "after")
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "unrelated")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["original", "other", "local", "alias"])
    }

    func test_Editor_LostRenameReplyRevokesWriteAccessAndPreservesRecovery() async throws {
        let root = try fixture(), original = try file(root, "original", "before"), edit = try file(root, "local", "after")
        let service = makeService(FixtureTransport(root: root, uncertainCommit: true))
        let binding = try await service.editorBinding(at: selectedURL(original))
        do {
            _ = try await service.saveEditedFile(edit, binding: binding)
            XCTFail("lost publication reply must require inspection")
        } catch let error as RemoteUploadRecoveryError {
            XCTAssertNil(binding.retained(after: error))
            let message = await AppViewModel.editorUploadFailure(error)
            XCTAssertEqual(message.status, error.localizedDescription, "do not describe an unknown outcome as a failed write")
            XCTAssertEqual(message.editor, error.localizedDescription)
            let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let recovery = try XCTUnwrap(entries.first { $0.lastPathComponent.hasPrefix(".sudocommander-recovery-") })
            XCTAssertTrue(error.localizedDescription.contains(recovery.path))
            XCTAssertEqual(try String(contentsOf: recovery.appendingPathComponent("original"), encoding: .utf8), "before")
        }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "after", "a lost reply is not a rejected write")
    }

    @MainActor
    func test_Editor_DraftRemainsSelectableWhenIdentityIsLost_TransportFailureCanRetry() async throws {
        let root = try fixture(), file = try file(root, "original", "before")
        let url = try selectedURL(file)
        let binding = try await makeService(FixtureTransport(root: root)).editorBinding(at: url)
        let request = SourceViewerRequest(url: file, editable: true, remoteBinding: binding, tempDirectory: root)
        XCTAssertTrue(request.allowsEditing(with: binding))
        let failedTransport = RemoteFileService(commandRunner: { _, _ in (255, Data(), Data("offline".utf8)) })
        do {
            _ = try await failedTransport.editorBinding(at: url)
            XCTFail("connection failure is not a verified binding")
        } catch { XCTAssertEqual(binding.retained(after: error), binding, "an offline read is not a changed identity") }
        let next = binding.retained(after: RemoteEditorBinding.changed)
        XCTAssertFalse(request.allowsEditing(with: next))
        let textView = try XCTUnwrap(CodeTextView.makeScrollView().documentView as? NSTextView)
        textView.string = "unsaved draft"
        textView.isEditable = request.allowsEditing(with: next)
        textView.setSelectedRange(NSRange(location: 0, length: 7))
        XCTAssertTrue(textView.isSelectable)
        XCTAssertEqual((textView.string as NSString).substring(with: textView.selectedRange()), "unsaved")
    }
}
