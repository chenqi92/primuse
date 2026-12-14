#if os(iOS)
import Darwin
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 自由首页大曲库防 OOM 与实机（如 SYQ 36.1 万首曲库）全样式渲染校验。
@MainActor
final class HomeFreeformReleasedLibraryTests: LibraryReleasedTwinTestCase {
    func testFreeformResolversAnswerFromCatalogWithoutReloadingReleasedModels() async throws {
        var songs = Self.fixture(prefix: "freeform-rel")
        songs[0].contentMetadata = SongContentMetadata(mood: "温暖", language: "国语")
        songs[0].year = 1998
        songs[1].contentMetadata = SongContentMetadata(mood: "抒情", language: "粤语")
        songs[1].year = 1995
        songs[4].genre = "Mandopop"
        songs[4].year = 2004

        let (library, _) = try makeLaunchedTwin("freeform-rel", songs: songs)
        await assertShadowMatches(library, "fixture")

        let blocks: [HomeFreeformBlock] = [
            HomeFreeformPreset.chineseHub.makeBlock(localizedTitle: HomeFreeformText.presetTitle),
            HomeFreeformPreset.mandopop.makeBlock(localizedTitle: HomeFreeformText.presetTitle),
            HomeFreeformPreset.cantopop.makeBlock(localizedTitle: HomeFreeformText.presetTitle),
            HomeFreeformPreset.nineties.makeBlock(localizedTitle: HomeFreeformText.presetTitle),
            HomeFreeformPreset.lossless.makeBlock(localizedTitle: HomeFreeformText.presetTitle),
            HomeFreeformBlock(
                title: "语种切片",
                displayStyle: .compactCards,
                source: .tagValue(field: .language, value: "国语", granularity: .songs)
            ),
            HomeFreeformBlock(
                title: "最近加入",
                displayStyle: .verticalList,
                source: .dynamicFeed(.recentlyAddedSongs)
            ),
        ]

        let snapshot = HomeFreeformSnapshotContext()
        let radio = AppServices.shared.radioStationsStore

        var loadedResults: [String: [String]] = [:]
        for block in blocks {
            let resolved = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
            loadedResults[block.id] = resolved.items.map(\.id)
        }
        XCTAssertFalse(loadedResults[blocks[0].id]?.isEmpty ?? true)
        XCTAssertFalse(loadedResults[blocks[1].id]?.isEmpty ?? true)
        XCTAssertFalse(loadedResults[blocks[2].id]?.isEmpty ?? true)

        let before = try await releaseForReal(library)
        let reader = try XCTUnwrap(library.readableCatalogReader)
        let dims = try await reader.read { try $0.freeformDimensionsSnapshot(limitPerDimension: 12) }
        XCTAssertTrue(dims.languages.map(\.value).contains("国语"))
        XCTAssertTrue(dims.languages.map(\.value).contains("粤语"))

        for block in blocks {
            let resolved = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
            XCTAssertEqual(
                resolved.items.map(\.id),
                loadedResults[block.id],
                "模型释放后区块 \(block.title) 必须从 SQLite 目录给出一致结果"
            )
        }

        assertNoLoadAndNoArrayRead(library, since: before, "Freeform Home resolvers while released")
    }
}

@MainActor
final class HomeFreeformRealDeviceTests: XCTestCase {
    /// 在宿主 App 内对当前设备真实曲库（只读，不写 UserDefaults / iCloud）测量全部 8 种展示样式的 SQLite 解析延迟、物理内存增量与 393pt 视口真实渲染截图。
    func testRealLibraryAllEightStylesResolutionMemoryAndScreenshots() async throws {
        let services = AppServices.shared
        let library = services.musicLibrary
        let player = services.playerService
        let radio = services.radioStationsStore

        // 等待宿主曲库目录及冷启动后台预热（discovery 映射 / Apple Music 同步 / 账号迁移）趋稳，避免把宿主 App 启动内存与版本戳变动混入基准
        for _ in 0..<100 where library.readableCatalogReader == nil {
            try await Task.sleep(for: .milliseconds(200))
        }
        var lastRevision = library.searchRevision
        var stableTicks = 0
        for _ in 0..<24 where stableTicks < 5 {
            try await Task.sleep(for: .milliseconds(500))
            if library.searchRevision == lastRevision {
                stableTicks += 1
            } else {
                lastRevision = library.searchRevision
                stableTicks = 0
            }
        }
        if let reader = library.readableCatalogReader {
            _ = try? await reader.read { try $0.songAndPlayableCountsBySource() }
        }

        let visibleMusicCount = LibraryCountsModel.musicSongCount(in: library) ?? library.musicSongCount

        let memBeforeMiB = Self.currentFootprintMiB()

        // 1. 测量真实曲库维度桶扫描耗时
        var dimElapsedMs: Double = 0
        var langSummary = ""
        if let reader = library.readableCatalogReader {
            let t0 = CFAbsoluteTimeGetCurrent()
            let dims = try await reader.read { try $0.freeformDimensionsSnapshot(limitPerDimension: 24) }
            dimElapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            langSummary = dims.languages.prefix(6).map { "\($0.value):\($0.songCount)" }.joined(separator: ",")
            XCTAssertLessThan(dimElapsedMs, 5_000, "大曲库维度桶扫描不得阻塞编辑器弹出: \(dimElapsedMs)ms")
        }

        // 2. 构造覆盖全部 8 种展示样式的自由首页方案（仅内存态，不写任何持久化偏好）
        let allEightBlocks: [HomeFreeformBlock] = [
            HomeFreeformPreset.chineseHub.makeBlock(localizedTitle: HomeFreeformText.presetTitle), // 1. colorBlocks
            HomeFreeformPreset.mandopop.makeBlock(localizedTitle: HomeFreeformText.presetTitle),   // 2. compactCards
            HomeFreeformPreset.cantopop.makeBlock(localizedTitle: HomeFreeformText.presetTitle),   // 3. horizontalList
            HomeFreeformBlock(                                                                     // 4. verticalList
                id: "b-recent-songs",
                title: HomeFreeformText.string("home_freeform_feed_recentlyAddedSongs"),
                displayStyle: .verticalList,
                itemLimit: 5,
                source: .dynamicFeed(.recentlyAddedSongs)
            ),
            HomeFreeformBlock(                                                                     // 5. coverCarousel
                id: "b-2000s-carousel",
                title: HomeFreeformText.presetTitle(.twoThousands),
                tintHex: HomeFreeformPreset.twoThousands.tintHex,
                displayStyle: .coverCarousel,
                itemLimit: 8,
                source: .customRule(
                    group: HomeFreeformPreset.twoThousands.ruleGroup,
                    granularity: .songs,
                    presetID: HomeFreeformPreset.twoThousands.rawValue
                )
            ),
            HomeFreeformBlock(                                                                     // 6. collageCard
                id: "b-90s-collage",
                title: HomeFreeformText.presetTitle(.nineties),
                tintHex: HomeFreeformPreset.nineties.tintHex,
                displayStyle: .collageCard,
                itemLimit: 1,
                source: .customRule(
                    group: HomeFreeformPreset.nineties.ruleGroup,
                    granularity: .summaryCard,
                    presetID: HomeFreeformPreset.nineties.rawValue
                )
            ),
            HomeFreeformBlock(                                                                     // 7. heroBanner
                id: "b-lossless-hero",
                title: HomeFreeformText.presetTitle(.lossless),
                tintHex: HomeFreeformPreset.lossless.tintHex,
                displayStyle: .heroBanner,
                itemLimit: 1,
                source: .customRule(
                    group: HomeFreeformPreset.lossless.ruleGroup,
                    granularity: .summaryCard,
                    presetID: HomeFreeformPreset.lossless.rawValue
                )
            ),
            HomeFreeformBlock(                                                                     // 8. coverGrid
                id: "b-rock-grid",
                title: HomeFreeformText.presetTitle(.rock),
                tintHex: HomeFreeformPreset.rock.tintHex,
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

        let scheme = HomeFreeformScheme(id: "device-verify", name: "实机全样式核验", blocks: allEightBlocks)
        let snapshot = HomeFreeformSnapshotContext()

        let resolveStart = CFAbsoluteTimeGetCurrent()
        var perBlockMetrics: [String] = []
        for block in allEightBlocks {
            let bt0 = CFAbsoluteTimeGetCurrent()
            let resolved = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
            let bms = (CFAbsoluteTimeGetCurrent() - bt0) * 1000
            perBlockMetrics.append(
                String(
                    format: "%@[%@]=%.1fms(items:%d,total:%d)",
                    resolved.headerTitle, block.displayStyle.rawValue, bms, resolved.items.count, resolved.totalCount
                )
            )
            XCTAssertLessThanOrEqual(
                resolved.playableSongIDs.count,
                HomeFreeformDataResolver.maxPlayableQueueIDs,
                "可播放队列 ID 必须严格受上限约束"
            )
        }
        let totalResolveMs = (CFAbsoluteTimeGetCurrent() - resolveStart) * 1000
        let memAfterColdMiB = Self.currentFootprintMiB()

        // 二次与三次稳态解析：核验缓存命中耗时与重复刷新零内存泄漏（三次差值剥离宿主启动期 103MB 同步索引 mmap）
        let steadyStart = CFAbsoluteTimeGetCurrent()
        for block in allEightBlocks {
            _ = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
        }
        let steadyResolveMs = (CFAbsoluteTimeGetCurrent() - steadyStart) * 1000
        let memAfterPass2MiB = Self.currentFootprintMiB()

        for block in allEightBlocks {
            _ = await HomeFreeformDataResolver.resolve(
                block: block, library: library, snapshot: snapshot, books: nil, radioStore: radio
            )
        }
        let memAfterPass3MiB = Self.currentFootprintMiB()
        let steadyDeltaMiB = memAfterPass3MiB - memAfterPass2MiB

        print(
            """
            [FREEFORM_DEVICE_BENCH] songs=\(visibleMusicCount) dimScanMs=\(String(format: "%.1f", dimElapsedMs)) \
            cold8BlocksMs=\(String(format: "%.1f", totalResolveMs)) steady8BlocksMs=\(String(format: "%.1f", steadyResolveMs)) \
            memBeforeMiB=\(String(format: "%.1f", memBeforeMiB)) memColdMiB=\(String(format: "%.1f", memAfterColdMiB)) \
            memPass2MiB=\(String(format: "%.1f", memAfterPass2MiB)) memPass3MiB=\(String(format: "%.1f", memAfterPass3MiB)) \
            steadyDeltaMiB=\(String(format: "%.2f", steadyDeltaMiB)) \
            langs=[\(langSummary)] blocks={\(perBlockMetrics.joined(separator: "; "))}
            """
        )

        XCTAssertLessThan(totalResolveMs, 6_000, "40 万首级曲库冷启动 8 种样式全量 SQLite 解析总耗时不得超过 6s: \(totalResolveMs)ms")
        XCTAssertLessThan(steadyResolveMs, 3_200, "40 万首级曲库稳态 8 种样式全量解析总耗时不得超过 3.2s: \(steadyResolveMs)ms")
        XCTAssertLessThan(memAfterPass3MiB, 650.0, "40 万首级曲库宿主总物理内存不得触及 Jetsam 风险区: \(memAfterPass3MiB) MiB")

        // 3. 在真实 UIWindowScene (iPhone 393x852 视口) 挂载全部核心界面并校验无横向溢出 + 采集实机快照
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let viewport = scene.screen.bounds.width > 0 ? scene.screen.bounds : CGRect(x: 0, y: 0, width: 393, height: 852)
        let window = UIWindow(windowScene: scene)
        window.frame = viewport
        window.overrideUserInterfaceStyle = .light
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // 3a. 浏览态自由画布（上半部：块状 / 小卡片 / 横向列表 / 纵向列表）
        let topScheme = HomeFreeformScheme(id: "top", name: "上半部", blocks: Array(allEightBlocks.prefix(4)))
        try await mountAndSnapshot(
            in: window,
            services: services,
            name: "syq-01-freeform-browse-styles-1to4",
            waitMs: 900
        ) {
            NavigationStack {
                ScrollView {
                    HomeFreeformCanvasView(
                        scheme: topScheme,
                        snapshot: snapshot,
                        editorMode: false,
                        cardSurface: Color(uiColor: .secondarySystemGroupedBackground),
                        onOpenSlice: { _ in }
                    )
                    .padding(.vertical, 12)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("首页")
            }
        }

        // 3b. 浏览态自由画布（下半部：横向封面 / 封面拼贴 / 焦点大卡 / 封面网格）
        let bottomScheme = HomeFreeformScheme(id: "bottom", name: "下半部", blocks: Array(allEightBlocks.suffix(4)))
        try await mountAndSnapshot(
            in: window,
            services: services,
            name: "syq-02-freeform-browse-styles-5to8",
            waitMs: 900
        ) {
            NavigationStack {
                ScrollView {
                    HomeFreeformCanvasView(
                        scheme: bottomScheme,
                        snapshot: snapshot,
                        editorMode: false,
                        cardSurface: Color(uiColor: .secondarySystemGroupedBackground),
                        onOpenSlice: { _ in }
                    )
                    .padding(.vertical, 12)
                }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("首页")
            }
        }

        // 3c. 「设置 › 外观 › 首页」右上角方案切换栏 + 所见即所得编辑态画布
        try await mountAndSnapshot(
            in: window,
            services: services,
            name: "syq-03-settings-editor-mode",
            waitMs: 700
        ) {
            FreeformToolbarPreviewHarness(scheme: scheme, snapshot: snapshot)
        }

        // 3d. 添加区块与 8 种展示方案图形直选面板
        try await mountAndSnapshot(
            in: window,
            services: services,
            name: "syq-04-block-editor-sheet",
            waitMs: 700
        ) {
            HomeFreeformBlockEditorSheet(initialBlock: nil) { _ in }
        }

        // 3e. 分类切片下钻详情页（国语流行）
        let mandoDestination = HomeFreeformSliceDestination.ruleSlice(
            title: HomeFreeformText.presetTitle(.mandopop),
            group: HomeFreeformPreset.mandopop.ruleGroup,
            sortOrder: .recentlyAdded,
            granularity: .songs,
            tintHex: HomeFreeformPreset.mandopop.tintHex
        )
        try await mountAndSnapshot(
            in: window,
            services: services,
            name: "syq-05-slice-detail-mandopop",
            waitMs: 900
        ) {
            NavigationStack {
                HomeFreeformSliceDetailView(destination: mandoDestination)
            }
        }
    }

    private func mountAndSnapshot<V: View>(
        in window: UIWindow,
        services: AppServices,
        name: String,
        waitMs: UInt64,
        @ViewBuilder content: () -> V
    ) async throws {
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
        let host = UIHostingController(rootView: wrapped)
        window.rootViewController = host
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()

        try await Task.sleep(for: .milliseconds(waitMs))
        host.view.layoutIfNeeded()

        let fittedWidth = host.sizeThatFits(
            in: CGSize(width: window.bounds.width, height: window.bounds.height)
        ).width
        XCTAssertLessThanOrEqual(
            fittedWidth,
            window.bounds.width + 1.0,
            "\(name) 横向宽度溢出视口: fitted=\(fittedWidth), viewport=\(window.bounds.width)"
        )

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = window.screen.scale
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func currentFootprintMiB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}

private struct FreeformToolbarPreviewHarness: View {
    let scheme: HomeFreeformScheme
    let snapshot: HomeFreeformSnapshotContext
    @State private var rawWorkspace: String

    init(scheme: HomeFreeformScheme, snapshot: HomeFreeformSnapshotContext) {
        self.scheme = scheme
        self.snapshot = snapshot
        let ws = HomeFreeformWorkspace(
            activeMode: .freeform(schemeID: scheme.id),
            schemes: [scheme]
        )
        _rawWorkspace = State(initialValue: ws.encoded())
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                HomeFreeformCanvasView(
                    scheme: scheme,
                    snapshot: snapshot,
                    editorMode: true,
                    cardSurface: Color(uiColor: .secondarySystemBackground),
                    onOpenSlice: { _ in }
                )
                .padding(.vertical, 12)
            }
            .navigationTitle("interface_editor_home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    HomeFreeformSchemeMenuButton(
                        workspaceRawValue: $rawWorkspace,
                        onRequestCreateScheme: { _ in },
                        onRequestRenameScheme: { _ in },
                        onRequestDeleteScheme: { _ in }
                    )
                    Button {} label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }
}
#endif
