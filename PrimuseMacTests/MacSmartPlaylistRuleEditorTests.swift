import AppKit
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@MainActor
final class MacSmartPlaylistRuleEditorTests: XCTestCase {
    func testAllReusedRuleEditorLocalizationKeysResolveInMainBundle() {
        let keys = [
            "min",
            "max",
            "smart_value_playlist_none",
            "smart_value_format_none",
            "smart_value_source_none",
            "smart_value_favorite_yes",
            "smart_value_favorite_no",
            "smart_date_recent_days",
            "smart_date_days_unit_short",
            "smart_rule_group",
            "smart_rule_group_excluded",
            "smart_rule_group_exclude",
            "smart_rule_group_add",
            "smart_rule_group_delete",
            "smart_rule_group_footer",
            "smart_rule_subgroup_add",
            "smart_rule_subgroup_delete",
            "smart_mac_between_groups",
            "smart_combinator_all_groups_and",
            "smart_combinator_any_group_or",
            "smart_combinator_all_groups_match",
            "smart_combinator_any_group_match",
        ]
        for key in keys {
            let resolved = Bundle.main.localizedString(forKey: key, value: "__MISSING__", table: nil)
            XCTAssertNotEqual(resolved, "__MISSING__", "Missing localization for \(key)")
            XCTAssertNotEqual(resolved, key, "Raw key leaked for \(key)")
        }
    }

    func testMacRuleValueControlsRenderDedicatedControlsInsteadOfBareTextFields() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacSmartRules-\(UUID().uuidString)", isDirectory: true)
        let library = MusicLibrary(storageDirectory: directory)
        addTeardownBlock { @MainActor in
            await library.stopCatalogMirror()
            try? FileManager.default.removeItem(at: directory)
        }
        await library.whenReady()
        let playlist = library.createPlaylist(name: "Focus Mix")

        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "src-mac-test", name: "Studio NAS", type: .webdav)
        sources.add(source)

        func hostControl(_ initialRule: SmartPlaylistRule) -> (NSWindow, NSHostingView<AnyView>) {
            var mutableRule = initialRule
            let binding = Binding(get: { mutableRule }, set: { mutableRule = $0 })
            let root = AnyView(
                MacSmartRuleValueControl(rule: binding)
                    .environment(library)
                    .environment(sources)
                    .frame(width: 380)
                    .padding(8)
            )
            let host = NSHostingView(rootView: root)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 80),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return (window, host)
        }

        // Between renders two text fields ("min" and "max").
        do {
            let (win, host) = hostControl(SmartPlaylistRule(field: .year, op: .between, value: "2000|2020"))
            defer { win.contentView = nil; win.orderOut(nil); win.close() }
            let fields = descendants(of: host).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            XCTAssertEqual(fields.count, 2)
            XCTAssertEqual(fields.map(\.stringValue), ["2000", "2020"])
        }

        // Date (relative days:N) renders an NSStepper and days numeric field.
        do {
            let (win, host) = hostControl(SmartPlaylistRule(field: .dateAdded, op: .greaterThan, value: "days:14"))
            defer { win.contentView = nil; win.orderOut(nil); win.close() }
            let steppers = descendants(of: host).compactMap { $0 as? NSStepper }
            XCTAssertEqual(steppers.count, 1)
            let fields = descendants(of: host).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            XCTAssertEqual(fields.first?.stringValue, "14")
        }

        // Date (exact ISO8601) renders an NSDatePicker without overwriting to days:7.
        do {
            let (win, host) = hostControl(SmartPlaylistRule(field: .lastPlayedAt, op: .equals, value: "2026-06-15T00:00:00Z"))
            defer { win.contentView = nil; win.orderOut(nil); win.close() }
            let pickers = descendants(of: host).compactMap { $0 as? NSDatePicker }
            XCTAssertEqual(pickers.count, 1)
        }

        // Playlist, format, source and favorite render menu controls rather than editable text fields.
        for rule in [
            SmartPlaylistRule(field: .isInPlaylist, op: .equals, value: playlist.id),
            SmartPlaylistRule(field: .fileFormat, op: .equals, value: AudioFormat.flac.rawValue),
            SmartPlaylistRule(field: .sourceID, op: .equals, value: source.id),
            SmartPlaylistRule(field: .isFavorite, op: .equals, value: "true"),
        ] {
            let (win, host) = hostControl(rule)
            defer { win.contentView = nil; win.orderOut(nil); win.close() }
            let editableFields = descendants(of: host).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            XCTAssertTrue(editableFields.isEmpty, "Field \(rule.field.rawValue) should use a picker instead of an editable text field")
            XCTAssertGreaterThan(host.fittingSize.width, 0)
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }

    func testTopLevelRuleGroupsEditorExposesAddGroupAndExcludeToggleInSingleAndMultiGroupModes() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacSmartGroups-\(UUID().uuidString)", isDirectory: true)
        let library = MusicLibrary(storageDirectory: directory)
        addTeardownBlock { @MainActor in
            await library.stopCatalogMirror()
            try? FileManager.default.removeItem(at: directory)
        }
        await library.whenReady()
        let sources = SourcesStore(storageDirectoryURL: directory)

        var observedGroups = [SmartPlaylistRuleEditorPolicy.defaultRuleGroup()]
        let window = mountInWindow(
            RuleGroupsHarness(initialGroups: observedGroups) { observedGroups = $0 }
                .environment(library)
                .environment(sources)
                .frame(width: 760)
                .padding(12),
            width: 780,
            height: 460
        )
        defer { window.contentView = nil; window.orderOut(nil); window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await skipUnlessSwiftUIAccessibilityIsAvailable(in: host)

        try await waitUntil(in: host, "single-group exclude toggle and add-group button rendered") {
            let ids = self.accessibilityIdentifiers(in: host)
            return ids.contains("macSmartRule.excludeToggle") && ids.contains("macSmartRule.addGroup")
        }
        XCTAssertEqual(accessibilityButtons(withIdentifier: "macSmartRule.excludeToggle", in: host).count, 1)
        XCTAssertEqual(accessibilityButtons(withIdentifier: "macSmartRule.addGroup", in: host).count, 1)

        // Pressing the top-level exclude toggle flips group 0's isExcluded flag.
        XCTAssertTrue(pressAccessibilityElement(identifier: "macSmartRule.excludeToggle", in: host))
        try await waitUntil(in: host, "top-level group 0 marked excluded") {
            observedGroups.first?.isExcluded == true
        }

        // Pressing Add Rule Group appends a second top-level group and exposes one exclude toggle per group.
        XCTAssertTrue(pressAccessibilityElement(identifier: "macSmartRule.addGroup", in: host))
        try await waitUntil(in: host, "multi-group mode shows two top-level exclude toggles") {
            observedGroups.count == 2
                && self.accessibilityButtons(withIdentifier: "macSmartRule.excludeToggle", in: host).count == 2
                && self.accessibilityIdentifiers(in: host).contains("macSmartRule.addGroup")
        }
    }

    // MARK: - Helpers

    private struct RuleGroupsHarness: View {
        @State var groups: [SmartPlaylistRuleGroup]
        @State var combinator: SmartPlaylistCombinator = .and
        let onUpdate: ([SmartPlaylistRuleGroup]) -> Void

        init(initialGroups: [SmartPlaylistRuleGroup], onUpdate: @escaping ([SmartPlaylistRuleGroup]) -> Void) {
            _groups = State(initialValue: initialGroups)
            self.onUpdate = onUpdate
        }

        var body: some View {
            MacSmartRuleGroupsEditor(
                groups: $groups,
                groupCombinator: $combinator,
                footerHint: "smart_rule_group_footer",
                onAddGroup: {
                    SmartPlaylistRuleEditorPolicy.appendTopLevelGroup(to: &groups)
                    onUpdate(groups)
                },
                onRemoveGroup: { id in
                    SmartPlaylistRuleEditorPolicy.removeTopLevelGroup(id: id, from: &groups)
                    onUpdate(groups)
                }
            )
            .onChange(of: groups) { _, newValue in
                onUpdate(newValue)
            }
        }
    }

    private func mountInWindow<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderFront(nil)
        return window
    }

    private func waitUntil(
        in view: NSView,
        timeout: Duration = .seconds(3),
        _ description: String,
        condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            view.layoutSubtreeIfNeeded()
            if condition() { return }
            await Task.yield()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(condition(), "Timed out waiting for: \(description)")
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func visitAccessibilityTree(in root: NSObject, _ visit: (NSObject) -> Void) {
        var visited = Set<ObjectIdentifier>()
        func walk(_ object: NSObject) {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return }
            visit(object)
            if let ax = object as? NSAccessibilityProtocol {
                if let children = ax.accessibilityChildren() as? [NSObject] {
                    for child in children { walk(child) }
                }
            } else if object.responds(to: #selector(NSAccessibilityProtocol.accessibilityChildren)),
                      let children = object.perform(#selector(NSAccessibilityProtocol.accessibilityChildren))?.takeUnretainedValue() as? [NSObject] {
                for child in children { walk(child) }
            }
            if let view = object as? NSView {
                for subview in view.subviews { walk(subview) }
            }
        }
        walk(root)
    }

    private func axString(_ object: NSObject, _ selector: Selector) -> String? {
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue() as? String
    }

    private func accessibilityIdentifiers(in root: NSObject) -> Set<String> {
        var identifiers = Set<String>()
        visitAccessibilityTree(in: root) { object in
            if let id = axString(object, #selector(NSAccessibilityProtocol.accessibilityIdentifier)), !id.isEmpty {
                identifiers.insert(id)
            }
        }
        return identifiers
    }

    private func accessibilityButtons(withIdentifier identifier: String, in root: NSObject) -> [NSObject] {
        var matches: [NSObject] = []
        visitAccessibilityTree(in: root) { object in
            guard axString(object, #selector(NSAccessibilityProtocol.accessibilityIdentifier)) == identifier,
                  let role = axString(object, #selector(NSAccessibilityProtocol.accessibilityRole)),
                  NSAccessibility.Role(rawValue: role) == .button else { return }
            matches.append(object)
        }
        return matches
    }

    private func pressAccessibilityElement(identifier: String, in root: NSObject) -> Bool {
        let pressSelector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        for candidate in accessibilityButtons(withIdentifier: identifier, in: root)
        where candidate.responds(to: pressSelector) {
            typealias PressIMP = @convention(c) (NSObject, Selector) -> ObjCBool
            let imp = unsafeBitCast(candidate.method(for: pressSelector), to: PressIMP.self)
            if imp(candidate, pressSelector).boolValue { return true }
        }
        return false
    }
}
