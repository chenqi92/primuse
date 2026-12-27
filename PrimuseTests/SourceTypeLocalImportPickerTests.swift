import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class SourceTypeLocalImportPickerTests: XCTestCase {
    private var window: UIWindow?
    private weak var previousKeyWindow: UIWindow?
    private var directory: URL?

    override func tearDown() async throws {
        IOSLocalDocumentPicker.madeForTesting = nil
        window?.rootViewController?.dismiss(animated: false)
        if let window { AccessibilityTreeForTests.tearDown(window) }
        window?.rootViewController = nil
        window = nil
        previousKeyWindow?.makeKey()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func testFirstTapOpensFilesAndFoldersTogether() async throws {
        let window = try await hostSourceTypeSelection()
        var modes: [LocalImportPickerMode] = []
        IOSLocalDocumentPicker.madeForTesting = { mode, _ in modes.append(mode) }

        var button = element("localImport.add", in: window)
        for _ in 0..<20 where button == nil {
            try await Task.sleep(for: .milliseconds(200))
            window.layoutIfNeeded()
            button = element("localImport.add", in: window)
        }
        guard let button else {
            let found = identifiers(in: window)
            return XCTFail("missing the 从文件添加 row; \(found.count) elements: \(found.prefix(60).joined(separator: " | "))")
        }
        XCTAssertTrue(button.accessibilityActivate())
        for _ in 0..<40 where modes.isEmpty { try await Task.sleep(for: .milliseconds(50)) }

        XCTAssertEqual(modes.first, .items)
        // 默认收起远端协议与网盘分类，不铺出 SMB/WebDAV/网盘长列表；点开分类后再显示，再点收起。
        let protocolHeader = try XCTUnwrap(element("sourceCategory.protocol", in: window))
        XCTAssertNotNil(element("sourceCategory.cloudDrive", in: window))
        XCTAssertNil(element("sourceType.smb", in: window))
        XCTAssertNil(element("sourceType.webdav", in: window))
        XCTAssertNil(element("sourceType.baiduPan", in: window))

        XCTAssertTrue(protocolHeader.accessibilityActivate())
        var smbRow: NSObject?
        for _ in 0..<20 where smbRow == nil {
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
            smbRow = element("sourceType.smb", in: window)
        }
        XCTAssertNotNil(smbRow)
        XCTAssertNotNil(element("sourceType.webdav", in: window))
        XCTAssertNil(element("sourceType.baiduPan", in: window))

        let expandedHeader = try XCTUnwrap(element("sourceCategory.protocol", in: window))
        XCTAssertTrue(expandedHeader.accessibilityActivate())
        for _ in 0..<20 where element("sourceType.smb", in: window) != nil {
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
        }
        XCTAssertNil(element("sourceType.smb", in: window))
    }

    private func hostSourceTypeSelection() async throws -> UIWindow {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SourceTypePicker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
        let appleMusic = AppleMusicService(playbackSettings: PlaybackSettingsStore(defaults: defaults), library: library)
        let root = NavigationStack { SourceTypeSelectionView(onAdd: { _ in }) }
            .environment(ThemeService())
            .environment(appleMusic)
            .environment(sources)
            .environment(AppServices.shared.musicIntelligence)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // 无障碍树只在辅助功能开着时才建,用测试工具取窗口(见 `AccessibilityTreeForTests`)。
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        // 列表只建看得见的行:窗口拉高,「本地」那一组不用滚动就在里面。
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 4_000)
        window.rootViewController = UIHostingController(rootView: root)
        previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        window.makeKeyAndVisible()
        self.window = window
        window.rootViewController?.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(800))
        return window
    }

    private func identifiers(in root: NSObject) -> [String] {
        var out: [String] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            let id = object.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                ? (object.value(forKey: "accessibilityIdentifier") as? String) ?? "" : ""
            let label = object.accessibilityLabel ?? ""
            if !id.isEmpty || !label.isEmpty { out.append("\(type(of: object)):\(id):\(label)") }
            let count = object.accessibilityElementCount()
            if count > 0, count < 2_000 {
                for index in 0..<count { if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) } }
            }
            if let view = object as? UIView { for child in view.subviews where !child.isHidden { visit(child) } }
        }
        visit(root)
        return out
    }

    private func element(_ identifier: String, in root: NSObject) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return nil }
            if object.responds(to: NSSelectorFromString("accessibilityIdentifier")),
               (object.value(forKey: "accessibilityIdentifier") as? String) == identifier {
                return object
            }
            let count = object.accessibilityElementCount()
            if count > 0, count < 2_000 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject, let hit = visit(child) { return hit }
                }
            }
            if let view = object as? UIView {
                for child in view.subviews where !child.isHidden {
                    if let hit = visit(child) { return hit }
                }
            }
            return nil
        }
        return visit(root)
    }
}
