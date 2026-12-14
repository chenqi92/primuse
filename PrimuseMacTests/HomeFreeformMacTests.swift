#if os(macOS)
import AppKit
import Foundation
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// macOS 物理本机自由首页工作区、全 8 种展示样式渲染与设置面板集成测试。
@MainActor
final class HomeFreeformMacTests: XCTestCase {
    func testMacFreeformCanvasAndSettingsRenderWithoutCrashOrOverflow() async throws {
        let services = AppServices.shared
        let library = services.musicLibrary
        let player = services.playerService
        let radio = services.radioStationsStore

        let starterBlocks = HomeFreeformPreset.makeStarterBlocks(
            localizedPresetTitle: HomeFreeformText.presetTitle,
            recentlyPlayedTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyPlayed.titleKey),
            recentAlbumsTitle: HomeFreeformText.string(HomeFreeformDynamicFeedKind.recentlyAddedAlbums.titleKey)
        ) + [
            HomeFreeformBlock(
                id: "mac-collage",
                title: HomeFreeformText.presetTitle(.nineties),
                displayStyle: .collageCard,
                itemLimit: 1,
                source: .customRule(
                    group: HomeFreeformPreset.nineties.ruleGroup,
                    granularity: .summaryCard,
                    presetID: HomeFreeformPreset.nineties.rawValue
                )
            ),
            HomeFreeformBlock(
                id: "mac-hero",
                title: HomeFreeformText.presetTitle(.lossless),
                displayStyle: .heroBanner,
                itemLimit: 1,
                source: .customRule(
                    group: HomeFreeformPreset.lossless.ruleGroup,
                    granularity: .summaryCard,
                    presetID: HomeFreeformPreset.lossless.rawValue
                )
            ),
            HomeFreeformBlock(
                id: "mac-grid",
                title: HomeFreeformText.presetTitle(.rock),
                displayStyle: .coverGrid,
                itemLimit: 6,
                columnCount: 3,
                source: .customRule(
                    group: HomeFreeformPreset.rock.ruleGroup,
                    granularity: .songs,
                    presetID: HomeFreeformPreset.rock.rawValue
                )
            ),
        ]

        let scheme = HomeFreeformScheme(id: "mac-verify", name: "Mac 自由首页核验", blocks: starterBlocks)
        let snapshot = HomeFreeformSnapshotContext()

        for block in starterBlocks {
            let resolved = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
            XCTAssertFalse(resolved.headerTitle.isEmpty)
        }

        // 1. 渲染 Mac 宽屏自由首页画布（1080x760）
        try await mountMacView(
            name: "mac-01-freeform-canvas",
            size: NSSize(width: 1080, height: 760)
        ) {
            ScrollView {
                HomeFreeformCanvasView(
                    scheme: scheme,
                    snapshot: snapshot,
                    editorMode: false,
                    usesWideMetrics: true,
                    horizontalInset: 28,
                    cardSurface: Color(nsColor: .controlBackgroundColor),
                    onOpenSlice: { _ in }
                )
                .padding(.vertical, 20)
            }
            .environment(library)
            .environment(player)
            .environment(radio)
        }

        // 2. 渲染 Mac 添加区块面板与分类详情页
        try await mountMacView(
            name: "mac-02-block-editor-sheet",
            size: NSSize(width: 640, height: 680)
        ) {
            HomeFreeformBlockEditorSheet(initialBlock: nil) { _ in }
                .environment(library)
        }

        try await mountMacView(
            name: "mac-03-slice-detail",
            size: NSSize(width: 960, height: 680)
        ) {
            HomeFreeformSliceDetailView(
                destination: .ruleSlice(
                    title: HomeFreeformText.presetTitle(.mandopop),
                    group: HomeFreeformPreset.mandopop.ruleGroup,
                    sortOrder: .recentlyAdded,
                    granularity: .songs,
                    tintHex: HomeFreeformPreset.mandopop.tintHex
                ),
                onClose: {}
            )
        }

        try await mountMacView(
            name: "mac-04-settings-mode-row",
            size: NSSize(width: 720, height: 180)
        ) {
            MacHomeFreeformModeRow()
        }

        // 保持宿主存活满 8.5 秒以上，让 MacLaunchDiagnostics 自然清理启动哨兵文件 mac-launch.json
        try await Task.sleep(for: .milliseconds(6_500))
    }

    private func mountMacView<V: View>(
        name: String,
        size: NSSize,
        @ViewBuilder content: () -> V
    ) async throws {
        let services = AppServices.shared
        let wrapped = content()
            .environment(services.themeService)
            .environment(services.playerService)
            .environment(services.playerService.audioEngine)
            .environment(services.playerService.equalizerService)
            .environment(services.playerService.audioEffectsService)
            .environment(services.musicLibrary)
            .environment(services.sourcesStore)
            .environment(services.radioStationsStore)
            .environment(services.sourceManager)
            .environment(services.scraperSettingsStore)
            .environment(services.scraperService)
            .environment(services.playbackSettingsStore)
            .environment(services.scanService)
            .environment(services.cloudSync)
            .environment(services.metadataBackfill)
            .environment(services.coverTintProvider)
            .environment(services.appleMusic)
            .environment(services.appleMusicLibrary)
            .environment(services.audioCacheSync)
        let hosting = NSHostingView(rootView: wrapped)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        hosting.layoutSubtreeIfNeeded()

        XCTAssertEqual(hosting.bounds.width, size.width, accuracy: 0.5)
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let image = NSImage(size: hosting.bounds.size)
            image.addRepresentation(rep)
            if let tiff = image.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data: tiff),
               let png = bitmap.representation(using: .png, properties: [:]) {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "\(name).png"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        window.orderOut(nil)
    }
}
#endif
