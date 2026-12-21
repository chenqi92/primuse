import XCTest
import UniformTypeIdentifiers
@testable import Primuse

final class LocalFileSelectionTests: XCTestCase {
    func testMixedSelectionUsesMetadataAndKeepsOnlyOutermostRoots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Albums.flac", isDirectory: false)
        let child = folder.appendingPathComponent("Disc 1")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let nested = child.appendingPathComponent("Nested.flac")
        let sibling = root.appendingPathComponent("Albums.flac-2.flac")
        try Data([1]).write(to: nested)
        try Data([2]).write(to: sibling)

        let mixed = try LocalFileSelection([nested, sibling, child, folder, sibling])
        XCTAssertEqual(mixed.urls.map(\.path), [sibling.path, folder.path])
        XCTAssertEqual(mixed.items.map(\.isDirectory), [false, true])
        XCTAssertNil(mixed.singleDirectory)
        XCTAssertEqual(try LocalFileSelection([folder, nested]).singleDirectory?.path, folder.path)
        XCTAssertFalse(try LocalFileSelection([sibling]).containsDirectory)
    }

    func testMissingItemIsNotGuessedFromItsExtension() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac")
        XCTAssertThrowsError(try LocalFileSelection([missing]))
    }

    func testPickerModesKeepFileProviderFallbackSeparate() {
        XCTAssertTrue(LocalImportPickerMode.items.contentTypes.contains(.audio))
        XCTAssertTrue(LocalImportPickerMode.items.contentTypes.contains(.folder))
        XCTAssertTrue(LocalImportPickerMode.referenceFiles.contentTypes.contains(.audio))
        XCTAssertFalse(LocalImportPickerMode.referenceFiles.contentTypes.contains(.folder))
        XCTAssertEqual(LocalImportPickerMode.referenceFolder.contentTypes, [.folder])
    }
}

#if DEBUG && os(iOS)
import SwiftUI
import UIKit

@MainActor
final class LocalMediaPickerDialogTests: XCTestCase {
    private struct Host: View {
        @State private var mode: LocalImportPickerMode? = .items

        var body: some View {
            Color.clear.modifier(LocalMediaPicker(
                mode: $mode,
                onCopy: { _ in XCTFail("Copy requires an explicit choice") },
                onReference: { _, _ in XCTFail("Reference requires an explicit choice") }
            ))
        }
    }

    func testSessionConsumesEachSelectionOnceAndIgnoresCancellation() {
        let movie = URL(fileURLWithPath: "/Movie.mp4")
        let folder = URL(fileURLWithPath: "/Films", isDirectory: true)
        let first = LocalPickerSession()
        XCTAssertNil(first.dismiss())
        XCTAssertEqual(first.picked([movie]), [movie])
        XCTAssertNil(first.picked([movie]))
        XCTAssertNil(first.dismiss())
        let cancelled = LocalPickerSession()
        XCTAssertNil(cancelled.dismiss())
        let next = LocalPickerSession()
        XCTAssertNil(next.picked([folder]))
        XCTAssertEqual(next.dismiss(), [folder])
        XCTAssertNil(next.dismiss())
    }

    func testSelectionIsShownWhenFilesReturnsAfterDismissal() async throws {
        try await checkMixedRoots(dismissBeforeDelegate: true)
    }

    func testMixedRootsOfferBothActionsAfterDismissingPicker() async throws {
        try await checkMixedRoots(dismissBeforeDelegate: false)
    }

    private func checkMixedRoots(dismissBeforeDelegate: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Folder")
        let file = root.appendingPathComponent("Sample.flac")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: file)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Host())
        var picker: UIDocumentPickerViewController?
        IOSLocalDocumentPicker.madeForTesting = { _, controller in picker = controller }
        defer {
            IOSLocalDocumentPicker.madeForTesting = nil
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        for _ in 0..<100 {
            if picker?.viewIfLoaded?.window != nil, host.presentedViewController?.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let controller = try XCTUnwrap(picker)
        XCTAssertTrue(controller.allowsMultipleSelection)
        let delegate = try XCTUnwrap(controller.delegate)
        if dismissBeforeDelegate {
            host.dismiss(animated: false)
            for _ in 0..<50 where host.presentedViewController != nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(host.presentedViewController)
            await Task.yield()
        }
        delegate.documentPicker?(controller, didPickDocumentsAt: [folder, file])
        for _ in 0..<100 where !(host.presentedViewController is UIAlertController) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, String(localized: "local_add_title"))
        XCTAssertEqual(alert.message, String(format: String(localized: "local_add_count"), 2))
        let actions = alert.actions.compactMap(\.title)
        XCTAssertTrue(actions.contains(String(localized: "local_add_reference")))
        XCTAssertTrue(actions.contains(String(localized: "local_import_copy_title")))
        XCTAssertTrue(alert.actions.contains { $0.style == .cancel })
    }
}
#endif
