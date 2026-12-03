import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private enum SourceAlert: Identifiable {
    case confirm(SourceCacheRequest)
    case completed(SourceCacheCompletion)
    case appleMusicRemoval(MusicSource)
    #if os(iOS)
    case localImport(SourceLocalImportAlert)
    case managedCopyRemoval(MusicSource)
    #endif

    var id: String {
        switch self {
        case .confirm(let request): "confirm-\(request.id.uuidString)"
        case .completed(let completion): "completed-\(completion.id.uuidString)"
        case .appleMusicRemoval(let source): "apple-music-removal-\(source.id)"
        #if os(iOS)
        case .localImport(let alert): "local-import-\(alert.id.uuidString)"
        case .managedCopyRemoval(let source): "managed-copy-removal-\(source.id)"
        #endif
        }
    }
}

#if os(iOS)
private struct SourceLocalImportAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}
#endif

private struct SourceCacheRequest: Identifiable {
    let id = UUID()
    let source: MusicSource
    let songs: SourceCacheSongs
    let estimate: SourceCacheEstimate
}

private struct SourceCacheRun: Identifiable {
    let id = UUID()
    let sourceID: String
    let sourceName: String
    let songs: SourceCacheSongs
    let estimate: SourceCacheEstimate
}

private struct SourceCacheCompletion: Identifiable {
    let id = UUID()
    let sourceName: String
    let result: OfflineDownloadBatchResult
}

/// 整源缓存的估算(`SourceManager.offlineSourceCacheEstimate`):只有计数,不再带整源还没缓存的歌曲 id。
private typealias SourceCacheEstimate = SourceManager.OfflineSourceCacheEstimate

/// Shown on a source card while none of its addresses answers on the current
/// network. A source that only has a local address also gets the one piece of
/// advice that would have prevented the outage.
struct SourceUnreachableNotice: View {
    let source: MusicSource

    var body: some View {
        let guidance = PlaybackSourceOutageGuidance.resolve(
            routeHosts: source.connectionCandidates.map { $0.endpoint?.host }
        )
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("source_card_unreachable")
                if guidance == .addRemoteRoute, source.connectionConfiguration?.effectiveSelectedRoute == nil {
                    Text("source_card_unreachable_add_route_hint")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Color.orange.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }
}

struct SourceConnectionRouteStrip: View {
    let source: MusicSource
    let activeKind: SourceConnectionCandidateKind?
    let lastSuccessfulKind: SourceConnectionCandidateKind?

    @Environment(SourcesStore.self) private var sourceStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(ScanService.self) private var scanService

    var body: some View {
        let candidates = source.configuredConnectionCandidates
        let selectedKind = source.connectionConfiguration?.effectiveSelectedRoute
        VStack(alignment: .leading, spacing: 8) {
            if candidates.count > 1 || selectedKind != nil {
                HStack(spacing: 8) {
                    Text("source_connection_route")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button {
                        SourceRouteNaming.select(
                            nil, sourceID: source.id, sourceStore: sourceStore,
                            sourceManager: sourceManager, scanService: scanService
                        )
                    } label: {
                        Label("source_address_transport_automatic", systemImage: selectedKind == nil ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityAddTraits(selectedKind == nil ? .isSelected : [])
                }
            }
            // 地址放得下就并排；放不下改成一条一行，长地址折行，不从中间截掉。
            SourceRouteCandidatesLayout(spacing: 7) {
                ForEach(candidates) { candidate in
                    routeSegment(candidate)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func routeSegment(_ candidate: SourceConnectionCandidate) -> some View {
        let presentation = SourceConnectionRoutePresentationState.resolve(
            candidate: candidate.kind,
            active: activeKind,
            lastSuccessful: lastSuccessfulKind
        )
        let isActive = presentation == .active
        let isRecent = presentation == .recent
        let isHighlighted = isActive || isRecent
        let tint = SourceRouteNaming.tint(for: candidate, in: source)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                SourceRouteChip(source: source, route: candidate, tapAction: .select)
                Spacer(minLength: 3)
                if isActive {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("current")
                    }
                    .font(.caption2.weight(.semibold))
                    .fixedSize()
                } else if isRecent {
                    HStack(spacing: 3) {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("source_connection_last_used")
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                }
            }
            .foregroundStyle(tint)

            Text(address(for: candidate))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            tint.opacity(isHighlighted ? (isActive ? 0.13 : 0.08) : 0.05),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isHighlighted ? tint.opacity(isActive ? 0.34 : 0.2) : Color.primary.opacity(0.075),
                    lineWidth: 0.8
                )
        }
        .pmAnimation(.hover, value: presentation)
        .accessibilityElement(children: .contain)
    }

    private func address(for candidate: SourceConnectionCandidate) -> String {
        SourceConnectionRouteText.address(for: candidate, sourceType: source.type)
    }
}

private struct SourceRouteCandidatesLayout: Layout {
    var spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let availableWidth = proposal.width ?? .infinity
        if let widths = horizontalWidths(for: subviews, availableWidth: availableWidth) {
            let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
            var maxHeight: CGFloat = 0
            for (subview, width) in zip(subviews, widths) {
                let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
                maxHeight = max(maxHeight, size.height)
            }
            let totalWidth = availableWidth.isFinite ? availableWidth : widths.reduce(0, +) + totalSpacing
            return CGSize(width: totalWidth, height: maxHeight)
        }
        let cellProposal = ProposedViewSize(width: availableWidth.isFinite ? availableWidth : nil, height: nil)
        var maxWidth: CGFloat = 0
        var totalHeight = spacing * CGFloat(max(0, subviews.count - 1))
        for subview in subviews {
            let size = subview.sizeThatFits(cellProposal)
            maxWidth = max(maxWidth, size.width)
            totalHeight += size.height
        }
        return CGSize(width: availableWidth.isFinite ? availableWidth : maxWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        if let widths = horizontalWidths(for: subviews, availableWidth: bounds.width) {
            var x = bounds.minX
            for (subview, width) in zip(subviews, widths) {
                subview.place(
                    at: CGPoint(x: x, y: bounds.minY),
                    proposal: ProposedViewSize(width: width, height: bounds.height)
                )
                x += width + spacing
            }
            return
        }
        let cellProposal = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for subview in subviews {
            let size = subview.sizeThatFits(cellProposal)
            subview.place(
                at: CGPoint(x: bounds.minX, y: y),
                proposal: ProposedViewSize(width: bounds.width, height: size.height)
            )
            y += size.height + spacing
        }
    }

    private func horizontalWidths(for subviews: Subviews, availableWidth: CGFloat) -> [CGFloat]? {
        let idealWidths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
        guard availableWidth.isFinite else { return idealWidths }
        if subviews.count == 1 { return [availableWidth] }
        let totalIdeal = idealWidths.reduce(0, +) + totalSpacing
        guard totalIdeal <= availableWidth + 0.5 else { return nil }
        let equalWidth = (availableWidth - totalSpacing) / CGFloat(subviews.count)
        if idealWidths.allSatisfy({ $0 <= equalWidth + 0.5 }) {
            return Array(repeating: equalWidth, count: subviews.count)
        }
        let extraPerCell = max(0, availableWidth - totalIdeal) / CGFloat(subviews.count)
        return idealWidths.map { $0 + extraPerCell }
    }
}

/// 线路的叫法、图标和地址。详情页的线路条和卡片上那一行共用。
enum SourceConnectionRouteText {
    static func title(for kind: SourceConnectionCandidateKind, sourceType: MusicSourceType) -> LocalizedStringKey {
        switch kind {
        case .localAddress:
            "source_connection_local"
        case .publicAddress:
            "source_connection_public_direct"
        case .alternative:
            "source_connection_route"
        case .vendorRemote:
            sourceType.usesSynologyConnectionMode
                ? "synology_connection_quickconnect"
                : "fnmusic_connection_fnconnect"
        }
    }

    static func iconName(for kind: SourceConnectionCandidateKind) -> String {
        switch kind {
        case .localAddress: "wifi"
        case .publicAddress, .alternative: "globe"
        case .vendorRemote: "point.3.connected.trianglepath.dotted"
        }
    }

    static func address(for candidate: SourceConnectionCandidate, sourceType: MusicSourceType) -> String {
        if let endpoint = candidate.endpoint {
            return SourceAddressInputPolicy.renderedAddress(for: endpoint, sourceType: sourceType)
        }
        return candidate.vendorIdentifier ?? sourceType.displayName
    }
}

private struct SourceCacheProgressState {
    let completedCount: Int
    let failedCount: Int
    let totalCount: Int
    let downloadedKnownBytes: Int64
    let remainingKnownBytes: Int64
    let unknownCount: Int
    let fraction: Double?

    /// 整源缓存这一轮的计数(见 `OfflineSourceCacheTally`):进度条和「N/M」同一个口径。
    init(tally: OfflineSourceCacheTally, inFlightBytes: Int64) {
        completedCount = tally.completedCount
        failedCount = tally.failedCount
        totalCount = tally.totalCount
        downloadedKnownBytes = tally.downloadedBytes(inFlightBytes: inFlightBytes)
        remainingKnownBytes = tally.remainingBytes(inFlightBytes: inFlightBytes)
        unknownCount = tally.unknownCount
        fraction = tally.fraction(inFlightBytes: inFlightBytes)
    }

    init(
        handledCount: Int,
        completedCount: Int,
        failedCount: Int,
        totalCount: Int,
        downloadedKnownBytes: Int64,
        estimatedKnownBytes: Int64,
        unknownCount: Int
    ) {
        self.completedCount = completedCount
        self.failedCount = failedCount
        self.totalCount = totalCount
        self.downloadedKnownBytes = downloadedKnownBytes
        remainingKnownBytes = max(0, estimatedKnownBytes - downloadedKnownBytes)
        self.unknownCount = unknownCount
        if estimatedKnownBytes > 0 {
            fraction = min(1, max(0, Double(downloadedKnownBytes) / Double(estimatedKnownBytes)))
        } else if totalCount > 0 {
            fraction = min(1, max(0, Double(handledCount) / Double(totalCount)))
        } else {
            fraction = nil
        }
    }
}

/// Snapshot of the scan scope when a directory picker is opened. Both source
/// screens use it to trigger one scan after the picker closes instead of
/// starting a scan for every checkbox tap.
struct SourceDirectorySelectionSession {
    let sourceID: String
    let previousDirectories: [String]
}

enum MetadataReadingText {
    static func string(_ key: String) -> String {
        NSLocalizedString(key, tableName: "MetadataReading", bundle: .main, comment: "")
    }
}

/// 桌面端不提供这个选择 —— 见 `MetadataReadingMode.offersUserSelection`。
#if !os(macOS)
struct MetadataBackfillPerformanceButton<Label: View>: View {
    @AppStorage(MetadataBackfillExecutionPolicy.readingModeDefaultsKey)
    private var storedMode = ""
    @AppStorage(MetadataBackfillExecutionPolicy.highPerformanceAfterScanDefaultsKey)
    private var legacyFast = false
    @State private var showingFastConfirmation = false
    private let label: (MetadataReadingMode) -> Label

    init(@ViewBuilder label: @escaping (MetadataReadingMode) -> Label) { self.label = label }

    private var mode: MetadataReadingMode {
        .resolve(storedValue: storedMode, legacyFastEnabled: legacyFast)
    }

    var body: some View {
        Menu {
            Picker(MetadataReadingText.string("title"), selection: Binding(
                get: { mode }, set: { selected in
                    if selected == .fast, mode != .fast {
                        showingFastConfirmation = true
                    } else {
                        storedMode = selected.rawValue
                    }
                }
            )) {
                ForEach(MetadataReadingMode.allCases, id: \.self) { option in
                    SwiftUI.Label(MetadataReadingText.string(option.rawValue), systemImage: option.symbol)
                        .tag(option)
                }
            }
        } label: {
            label(mode)
        }
        .accessibilityLabel(MetadataReadingText.string("title"))
        .accessibilityValue(MetadataReadingText.string(mode.rawValue))
        .accessibilityIdentifier("sources.metadataBackfillPerformance")
        #if DEBUG
        .task {
            // 取证用：`PRIMUSE_DEBUG_SHEET=fastReading` 打开音乐源页后直接弹出「开启全速读取？」。
            guard ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SHEET"] == "fastReading" else { return }
            try? await Task.sleep(for: .seconds(2))
            showingFastConfirmation = true
        }
        #endif
        .sheet(isPresented: $showingFastConfirmation) {
            MetadataFastReadingConfirmation {
                storedMode = MetadataReadingMode.fast.rawValue
                AppServices.shared.metadataBackfill.continueInBackgroundForUserAction()
            }
        }
    }
}

private struct MetadataFastReadingConfirmation: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pmHeightClass) private var heightClass
    let onConfirm: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(MetadataReadingText.string("fastWarningTitle"))
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(MetadataReadingText.string("fastWarningMessage"))
                    .font(.body.bold())
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sources.metadataBackfillFastWarning")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            MetadataFastReadingActions(onConfirm: {
                dismiss()
                onConfirm()
            }, onCancel: { dismiss() })
        }
        #if os(iOS)
        // 矮屏（iPhone SE、iPhone Duo 外屏）上半屏装不下时改停在装得下的高度；普通 iPhone 仍是半屏。
        .pmSheetSymmetricMargins()
        .pmFitsContentInSheet()
        .presentationDragIndicator(.visible)
        #else
        .frame(width: 440, height: 420)
        #endif
    }
}

/// 「开启全速读取？」底部的两颗按钮。
private struct MetadataFastReadingActions: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.pmHeightClass) private var heightClass
    #if os(iOS)
    @Environment(\.pmSheetContentOverflowed) private var contentOverflowed
    #endif

    /// 两颗按钮竖排要 160pt，手机横屏的 .medium 下正文只剩三十来点。半屏装不下的矮屏
    /// （iPhone Duo 外屏这类又宽又矮的）也改成并排，省出一行给正文。
    /// 换排布方向用布局容器而不是换一棵子树，旋转时按钮的身份不变。
    private var actionLayout: AnyLayout {
        heightClass.isCompact || prefersSideBySide
            ? AnyLayout(HStackLayout(spacing: 12))
            : AnyLayout(VStackLayout(spacing: 12))
    }

    private var prefersSideBySide: Bool {
        #if os(iOS)
        contentOverflowed
        #else
        false
        #endif
    }

    var body: some View {
        actionLayout {
            Button(action: onConfirm) {
                Text(MetadataReadingText.string("fastWarningConfirm"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .accessibilityIdentifier("sources.metadataBackfillFastConfirm")

            Button(role: .cancel, action: onCancel) {
                Text(MetadataReadingText.string("cancel"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("sources.metadataBackfillFastCancel")
        }
        .controlSize(.large)
        .padding(heightClass.value(24, compact: 16))
        .background(.background)
    }
}

extension MetadataReadingMode {
    var symbol: String {
        switch self {
        case .automatic: "bolt.badge.automatic"
        case .fast: "bolt.fill"
        case .energySaving: "leaf"
        case .paused: "pause.circle"
        }
    }
}
#endif

struct MetadataReadingStatusView: View {
    @Environment(MetadataBackfillService.self) private var backfill
    let sourceID: String

    var body: some View {
        if backfill.activeSourceIDs.contains(sourceID)
            || backfill.batchRereadingSourceIDs.contains(sourceID) {
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                let constraint = backfill.readingConstraint(forSource: sourceID)
                let status = MetadataReadingText.string(
                    constraint == .none ? backfill.readingMode.rawValue : constraint.rawValue
                )
                HStack(spacing: 5) {
                    Text(status)
                    if constraint != .cooling,
                       let rate = backfill.readingProgress[sourceID]?.songsPerMinute(at: .now) {
                        Text("·")
                        Text(String(
                            format: MetadataReadingText.string("rate"),
                            rate
                        ))
                        .monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SourceMetadataStatusCard<IdleContent: View>: View {
    @Environment(MetadataBackfillService.self) private var backfill
    let sourceID: String
    let openDetails: () -> Void
    @ViewBuilder var idleContent: () -> IdleContent

    var body: some View {
        let summary = backfill.sourceStatusSummary(forSource: sourceID)
        let remaining = max(summary.activeQueueCount, backfill.remainingCount(forSource: sourceID))
        let isReading = backfill.activeSourceIDs.contains(sourceID)
            || backfill.batchRereadingSourceIDs.contains(sourceID)
        if summary.showsSourceCard(isReading: isReading, remainingCount: remaining) {
            Button(action: openDetails) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        if isReading && backfill.readingMode != .paused {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: summary.cardProblemCount > 0
                                  ? "exclamationmark.circle" : "clock")
                        }
                        Text(title(isReading: isReading, remaining: remaining))
                            .font(.caption.weight(.semibold))
                        Spacer(minLength: 8)
                        Text("metadata_status_open")
                            .font(.caption2.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    Text(String(format: String(localized: "metadata_status_health_summary_format"),
                                remaining, summary.problemCount))
                        .font(.caption2)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                    MetadataReadingStatusView(sourceID: sourceID)
                }
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("sources.metadataStatus.\(sourceID)")
        } else {
            idleContent()
        }
    }

    private func title(isReading: Bool, remaining: Int) -> String {
        if backfill.readingMode == .paused, isReading || remaining > 0 {
            return MetadataReadingText.string("paused")
        }
        switch backfill.activityState(forSource: sourceID) {
        case .running, .retrying: return String(localized: "backfill_in_progress")
        case .waitingForWiFi: return String(localized: "backfill_waiting_for_wifi")
        case .retryPending: return String(localized: "metadata_status_state_retry")
        case .idle, .pending:
            return isReading ? String(localized: "backfill_in_progress")
                : String(localized: "metadata_status_title")
        }
    }
}

/// Sources page content. Push this from an existing NavigationStack to avoid
/// nested stacks resetting the back button or immediately dismissing the page.
struct SourcesContentView: View {
    /// 系统工具栏竖排到侧边时(iPhone Duo)非 nil:工具栏按钮带上标题,收进系统溢出菜单时看得懂。
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourceStore
    @Environment(MusicLibrary.self) private var library
    @Environment(AppleMusicLibraryService.self) private var appleMusicLibrary
    @Environment(AppleMusicService.self) private var appleMusic
    @Environment(ScanService.self) private var scanService
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(MetadataBackfillService.self) private var backfill
    @State private var showAddSource = false
    @State private var showTransfer = false
    @State private var editingSource: MusicSource?
    /// 上次没填完、进程被系统结束的源表单, 分别交给添加流程和编辑页。
    @State private var restoredNewSourceDraft: AddSourceDraftRestoration.Pending?
    @State private var restoredEditingDraft: AddSourceDraftRestoration.Pending?
    @State private var connectingSource: MusicSource?
    /// 连接失败页点了「修改地址」之后要编辑的那个源。两个 sheet 不能同时在飞,
    /// 先记在这里, 等连接 sheet 的 onDismiss 里再呈现编辑表单。
    @State private var pendingAddressEditSource: MusicSource?
    @State private var directorySelectionSession: SourceDirectorySelectionSession?
    @State private var optimisticallyHiddenIDs: Set<String> = []
    /// 删除后底部那条「已删除，撤销」。跟着这一页走，离开页面时和未落地的删除一起清掉。
    @State private var undoToasts = PMToastPresenter()
    @State private var pendingDeleteTasks: [String: Task<Void, Never>] = [:]
    @State private var diagnosingSource: MusicSource?
    @State private var browsingFoldersSource: MusicSource?
    /// 点了卡片:有文件的源进文件页,音乐服务器进概览,Apple Music 进资料库页。
    /// 点了卡片要打开的那一页。「选择目录」「管理目录」进来时文件页一进来就在勾选扫描目录;
    /// 这个标记跟着条目走 —— 另存一个状态的话,导航目的地读到的是旧值。
    @State private var openedSource: SourceDetailRoute?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var sourceAlert: SourceAlert?
    @State private var activeCacheRun: SourceCacheRun?
    /// 点了「缓存中」,等用户确认要不要停下来的那个源(#313)。
    @State private var stopCachingSource: MusicSource?
    @State private var preparingCacheSourceID: String?
    @State private var cachePreparationTask: Task<Void, Never>?
    @State private var cloudDirectoryNameRefreshID = UUID()
    /// Apple Music 授权请求在途。授权框是系统弹的, 期间按钮转圈防止重复点。
    @State private var isAuthorizingAppleMusic = false
    /// 各源磁盘占用(字节), 后台 .task 填充, 卡片读取。键为 source.id。
    @State private var sourceSizes: [String: Int64] = [:]
    #if os(iOS)
    @State private var showExistingLocalFileImporter = false
    @State private var localImportTargetSource: MusicSource?
    /// 这一页在屏幕上, 或只是被点进去的源详情页盖住。导入的结果提示只在这时给,
    /// 不在时留在 `ExistingLocalImportCoordinator` 里, 回到这一页再给。
    @State private var canPresentLocalImportOutcome = false
    #endif

    var body: some View {
        Group {
            if sources.isEmpty {
                emptyView.pmAppearFade(.contentAppear)
            } else {
                sourceList.pmAppearFade(.contentAppear)
            }
        }
            .navigationTitle("sources_title")
            .toolbarTitleDisplayMode(.inlineLarge)
            .pmVerticalBarTitleEdge()
            .pmToastHost(undoToasts)
            #if os(iOS)
            .onAppear {
                canPresentLocalImportOutcome = true
                presentLocalImportOutcomeIfNeeded()
            }
            .onChange(of: localImport.hasUnannouncedOutcome) { _, hasOutcome in
                if hasOutcome { presentLocalImportOutcomeIfNeeded() }
            }
            #endif
            .onDisappear {
                flushPendingDeletes()
                #if os(iOS)
                // 导入归 `ExistingLocalImportCoordinator`, 离开这一页照常拷完并扫描。
                canPresentLocalImportOutcome = openedSource != nil
                #endif
                // 点进某个源的详情页时这一页只是被盖住:下载前的准备照常跑完。
                guard openedSource == nil else { return }
                cachePreparationTask?.cancel()
                cachePreparationTask = nil
                preparingCacheSourceID = nil
                if let id = sourceAlert?.id {
                    AppAlertCoordinator.shared.cancel(.sourceOperation(id))
                    sourceAlert = nil
                }
            }
            .onChange(of: sourceAlert?.id, initial: true) { previousID, currentID in
                if let previousID, previousID != currentID {
                    AppAlertCoordinator.shared.cancel(.sourceOperation(previousID))
                }
                if let currentID, previousID != currentID {
                    AppAlertCoordinator.shared.enqueue(.sourceOperation(currentID))
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    #if !os(macOS)
                    MetadataBackfillPerformanceButton { mode in
                        PMToolbarItemLabel(
                            verbatim: MetadataReadingText.string("title"),
                            systemImage: mode.symbol,
                            titled: verticalBarEdge != nil
                        )
                        .foregroundStyle(mode == .fast ? Color.orange : Color.primary)
                    }
                    #endif

                    Button { showAddSource = true } label: {
                        PMToolbarItemLabel("add_source", systemImage: "plus", titled: verticalBarEdge != nil)
                    }
                        .accessibilityIdentifier("sources.add")
                    Button { showTransfer = true } label: {
                        Label(WiFiTransferText.string("nativeTitle"), systemImage: "laptopcomputer.and.iphone")
                    }.accessibilityIdentifier("sources.transfer")
                }
            }
            .sheet(isPresented: $showTransfer) { NavigationStack { WiFiTransferView() } }
            .sheet(isPresented: $showAddSource, onDismiss: { restoredNewSourceDraft = nil }) {
                SourceTypeSelectionView(
                    submitIntent: .continueToConnection,
                    restoredDraft: restoredNewSourceDraft,
                    onAdd: { source in
                        if MediaServerSourceCreationPolicy.requiresPreflight(
                            for: source.type,
                            isEditing: false
                        ) {
                            try sourceStore.addDurably(source)
                        } else if source.type == .local {
                            try sourceStore.addDurably(source)
                        } else {
                            sourceStore.add(source)
                        }
                        // 本地导入: 文件已拷进沙箱, add 后立即扫描入库, 让导入的歌
                        // 即时出现。需要远端目录的源会在目录选择会话结束后自动扫描。
                        if source.type == .local {
                            scanService.scanSource(
                                source,
                                sourceManager: sourceManager,
                                library: library,
                                sourceStore: sourceStore,
                                scraperService: scraperService
                            )
                        } else if MediaServerSourceCreationPolicy.requiresPreflight(
                            for: source.type,
                            isEditing: false
                        ) {
                            scanService.scanSource(
                                source,
                                sourceManager: sourceManager,
                                library: library,
                                sourceStore: sourceStore,
                                scraperService: scraperService
                            )
                        }
                    },
                    onConnectionStart: { source in
                        beginDirectorySelectionSession(for: currentSource(for: source))
                    },
                    onConnectionFinish: { _ in
                        finishDirectorySelectionSession()
                    },
                    onConnectionCancel: { source in
                        cancelDirectorySelectionSession()
                        Task { await sourceManager.removeConnector(for: source.id) }
                    }
                ) { source, stagedDirectories, onConfirm in
                    connectionSheet(
                        for: currentSource(for: source),
                        stagedDirectories: stagedDirectories,
                        onConfirm: onConfirm
                    )
                }
            }
            .sheet(item: $editingSource, onDismiss: { restoredEditingDraft = nil }) { source in
                AddSourceView(
                    sourceType: source.type,
                    editingSource: source,
                    restoredDraft: restoredEditingDraft
                ) { updated in
                    updateSource(updated.id) { $0 = updated }
                    scanService.removeSynologyAPI(for: updated.id)
                    Task { await sourceManager.refreshConnector(for: updated.id) }
                }
            }
            #if os(iOS)
            .onChange(of: AddSourceDraftRestoration.shared.pending, initial: true) { _, pending in
                guard pending != nil else { return }
                presentRestoredDraft()
            }
            #endif
            .sheet(item: $connectingSource, onDismiss: finishConnectionSheet) { source in
                connectionSheet(
                    for: source,
                    onEditAddress: { requestAddressEdit(for: source) }
                )
                .environment(\.directoryRescanAction, directoryRescanAction(for: source))
                .onAppear { beginDirectorySelectionSession(for: source) }
            }
            .sheet(item: $diagnosingSource) { source in
                SourceDiagnosticsView(source: source)
            }
            .sheet(item: $browsingFoldersSource) { source in
                NavigationStack {
                    HomeFolderManagementView(nodeID: LibraryFolderNodeID(
                        sourceID: source.id,
                        kind: .source,
                        normalizedRelativePath: ""
                    ))
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("done") { browsingFoldersSource = nil }
                        }
                    }
                }
            }
            #if os(iOS)
            .sheet(isPresented: $showExistingLocalFileImporter) {
                IOSLocalDocumentPicker(mode: .copyFiles) { result in
                    handleExistingLocalImport(result)
                }
            }
            #endif
            .alert(item: coordinatedSourceAlert) { alert in
                switch alert {
                case .confirm(let request):
                    return Alert(
                        title: Text("source_cache_all_title"),
                        message: Text(cacheConfirmationMessage(for: request)),
                        primaryButton: .default(Text("source_cache_all_confirm")) {
                            startCaching(request)
                        },
                        secondaryButton: .cancel(Text("cancel"))
                    )
                case .completed(let completion):
                    return Alert(
                        title: Text(cacheCompletionTitle(for: completion)),
                        message: Text(cacheCompletionMessage(for: completion)),
                        dismissButton: .default(Text("done"))
                    )
                case .appleMusicRemoval(let source):
                    return Alert(
                        title: Text("source_remove_apple_music_confirm_title"),
                        message: Text("source_remove_apple_music_confirm_message"),
                        primaryButton: .destructive(Text("source_remove_apple_music_confirm_action")) {
                            scheduleDelete(source)
                        },
                        secondaryButton: .cancel(Text("cancel"))
                    )
                #if os(iOS)
                case .localImport(let alert):
                    return Alert(
                        title: Text(alert.title),
                        message: Text(alert.message),
                        dismissButton: .default(Text("ok"))
                    )
                case .managedCopyRemoval(let source):
                    return Alert(
                        title: Text("source_remove_managed_confirm_title"),
                        message: Text("source_remove_managed_confirm_message"),
                        primaryButton: .destructive(Text("source_remove_managed_confirm_action")) {
                            scheduleDelete(source)
                        },
                        secondaryButton: .cancel(Text("cancel"))
                    )
                #endif
                }
            }
            .navigationDestination(item: $openedSource) { route in
                SourceDetailPage(
                    source: route.source,
                    actions: detailActions,
                    startsScopeEditing: route.startsScopeEditing
                )
            }
            #if DEBUG
            .task {
                // 调试构建:`PRIMUSE_DEBUG_OPEN_SOURCE=<源类型原始值>` 打开来源页后直接点进第一个这一类源
                // (编译机上无人值守截文件页、概览页用)。
                guard let raw = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_OPEN_SOURCE"],
                      !raw.isEmpty, !SourcesDebugLaunch.didOpenSource else { return }
                try? await Task.sleep(for: .seconds(2))
                guard let source = sources.first(where: { $0.type.rawValue == raw }) else { return }
                SourcesDebugLaunch.didOpenSource = true
                if ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SOURCE_SCOPE_EDITING"] == "1" {
                    openForDirectorySelection(source)
                } else {
                    openedSource = SourceDetailRoute(source: source)
                }
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: CloudDirectoryNameStore.didChangeNotification)) { _ in
                cloudDirectoryNameRefreshID = UUID()
            }
    }

    /// 卡片点进去的那一页借用的几件事。表单由这里搭、那一页自己弹。
    private var detailActions: SourceDetailActions {
        SourceDetailActions(
            scan: { source, mode in startSourceScan(currentSource(for: source), mode: mode) },
            connectionSheet: { source, onEditAddress in
                let current = currentSource(for: source)
                return AnyView(
                    connectionSheet(for: current, onEditAddress: onEditAddress)
                        .environment(\.directoryRescanAction, directoryRescanAction(for: current))
                        .onAppear { beginDirectorySelectionSession(for: current) }
                )
            },
            connectionSheetDidClose: { finishDirectorySelectionSession() },
            editSheet: { source in
                AnyView(
                    AddSourceView(sourceType: source.type, editingSource: currentSource(for: source)) { updated in
                        updateSource(updated.id) { $0 = updated }
                        scanService.removeSynologyAPI(for: updated.id)
                        Task { await sourceManager.refreshConnector(for: updated.id) }
                    }
                )
            }
        )
    }

    private var coordinatedSourceAlert: Binding<SourceAlert?> {
        Binding(
            get: {
                guard let alert = sourceAlert,
                      AppAlertCoordinator.shared.activeRequest == .sourceOperation(alert.id) else {
                    return nil
                }
                return alert
            },
            set: { newValue, _ in
                guard newValue == nil,
                      case .sourceOperation(let id) = AppAlertCoordinator.shared.activeRequest else {
                    return
                }
                if sourceAlert?.id == id {
                    sourceAlert = nil
                }
                AppAlertCoordinator.shared.finish(.sourceOperation(id))
            }
        )
    }

    private var emptyView: some View {
        ContentUnavailableView {
            Label("no_sources", systemImage: "externaldrive.badge.plus")
        } description: { Text("no_sources_desc") } actions: {
            Button { showAddSource = true } label: {
                Label("add_source", systemImage: "plus.circle.fill")
                    .font(.body).fontWeight(.semibold)
                    .frame(maxWidth: 240).padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .prominentLabelOnAccent()
        }
    }

    private var sourceList: some View {
        // CloudDirectoryNameStore 不是可观察对象, 目录名变化只能靠这个令牌把 body 拉回来重算。
        // 卡片是本视图的私有方法, 父 body 一重算目录名就跟着重取, 所以令牌在这里读到即可,
        // 不必再拼进每张卡片的 .id ── 那样任意一个源改名都会销毁重建所有源卡片。
        _ = cloudDirectoryNameRefreshID
        let activeSourceCacheIDs = sourceManager.activeOfflineSourceCacheSourceIDs
        let accountSourceIDs = SourceCardPresentationPolicy.sourceIDsShowingAccount(sources)
        // 每个源单独一段,读起来是一张张卡片;分区标题挂在这一类的第一张上。
        let hasRemoteSources = sources.contains { OfflineModeState.supportsOfflineMode(for: $0.type) }
        return List {
            if hasRemoteSources {
                Section {
                    globalOfflineModeRow
                }
            }
            ForEach(groupedSources, id: \.0) { category, items in
                ForEach(items) { source in
                    Section {
                        sourceCard(
                            source,
                            activeSourceCacheIDs: activeSourceCacheIDs,
                            showsAccount: accountSourceIDs.contains(source.id)
                        )
                    } header: {
                        if source.id == items.first?.id {
                            Text(category.displayName)
                        }
                    }
                }
            }
        }
        #if os(iOS)
        .listSectionSpacing(14)
        #endif
        .serverCatalogPullToRefresh()
        .task(id: sources.map(\.id).joined(separator: ",")) {
            // 后台逐源算磁盘占用, 一次性重建字典(顺带清掉已删源的残留键)。
            // diskUsage 内部走后台枚举, 不卡主线程。只让源列表结构变化触发；
            // 扫描期间 songCount 会高频变化，把它放进 task id 会反复取消并
            // 重启整轮磁盘枚举，正是大库来源页滚动卡顿的一部分。
            // 和点进去那一页右上角的「本机占用」同一个口径(含离线下载);
            // 本机导入的源算的是导入进来的歌本身。
            var sizes: [String: Int64] = [:]
            for source in sources {
                guard let size = await SourcePageCatalog.storageUsage(
                    sourceID: source.id,
                    library: library, sourceManager: sourceManager // 模型不在内存里时从目录对离线下载;答不了就整轮不更新(U10)
                )?.totalBytes else { return }
                if Task.isCancelled { return }
                sizes[source.id] = size
            }
            sourceSizes = sizes
        }
        .task(id: "metadata-status-\(sources.map(\.id).joined(separator: ","))") {
            // Source cards read cached, disjoint metadata counts. Refresh once
            // when the source topology changes; worker updates publish later
            // revisions without rescanning the library from every card body.
            await backfill.refreshStatusSnapshotOffMain()
        }
    }

    private var globalOfflineModeRow: some View {
        let isGlobal = sourceManager.isGlobalOfflineMode
        let partialCount = sourceManager.activeManualOfflineSourceCount
        return Toggle(
            isOn: Binding(
                get: { sourceManager.isGlobalOfflineMode },
                set: { sourceManager.setGlobalOfflineMode($0) }
            )
        ) {
            HStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isGlobal ? .white : (partialCount > 0 ? .orange : .secondary))
                    .frame(width: 30, height: 30)
                    .background(
                        isGlobal ? Color.orange.gradient : Color.primary.opacity(0.07).gradient,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("offline_mode_title")
                        .font(.body.weight(.medium))
                    if !isGlobal, partialCount > 0 {
                        Text(String(format: String(localized: "offline_mode_partial_count_format"), partialCount))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .tint(.orange)
        .accessibilityIdentifier("sources.offlineMode.global")
    }

    private func sourceCard(
        _ source: MusicSource,
        activeSourceCacheIDs: Set<String>,
        showsAccount: Bool
    ) -> some View {
        let dirs = source.scannedDirectories
        // 卡片主体刻意不读 `scanStates`, 也不读整库引用 —— 这两样在扫描期间每秒
        // 都在变, 读一下就意味着整张卡片(连同长按菜单和滑动操作)跟着重建。真正
        // 跟着动的几小块各自向下订阅, 整源歌曲清单等到按下去那一刻再取。
        let hasPlayableSongs = SourceCachePlayableSources.shared.hasPlayableSongs(source.id, library: library)
        let cachePresentation = SourceCachePresentationPolicy.resolve(
            sourceID: source.id,
            preparingSourceID: preparingCacheSourceID,
            locallyTrackedBatchSourceID: activeCacheRun?.sourceID,
            activeBatchSourceIDs: activeSourceCacheIDs
        )
        let isSourceCaching = cachePresentation.isCachingCurrentSource

        // 卡片:点进去是什么和现在走的线路、几个数字、一行状态,底下是自动刷新和主按钮。
        // 其余(目录、读取标签、本机移除、隐藏歌单)都在点进去的那一页。
        return VStack(alignment: .leading, spacing: 14) {
            // 不用 Button 包着:头上那颗线路标签自己能点(换线路),套在按钮里就点不到了。
            VStack(alignment: .leading, spacing: 14) {
                SourceCardHeader(
                    source: source,
                    openHint: sourceCardOpenHint(for: source),
                    showsAccount: showsAccount
                )
                sourceCardMetrics(source, dirs: dirs)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                openedSource = SourceDetailRoute(source: source)
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                openedSource = SourceDetailRoute(source: source)
            }
            .accessibilityIdentifier("sources.card.\(source.id)")

            if source.type == .googleDrive,
               GoogleDrivePickerPolicy.showsLegacyAccessReminder(
                   storedMode: source.googleDriveAccessMode,
                   configuredRoots: dirs
               ) {
                GoogleDriveAccessChangeNotice()
            }

            sourceCardFooter(source, dirs: dirs, isSourceCaching: isSourceCaching)
        }
        .padding(.vertical, 8)
        .id(source.id)
        .opacity(source.isEnabled ? 1.0 : 0.55)
        .confirmationDialog(
            String(format: String(localized: "source_cache_stop_title_format"), source.name),
            isPresented: Binding(
                get: { stopCachingSource?.id == source.id },
                set: { if !$0 { stopCachingSource = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("source_cache_stop_action", role: .destructive) {
                sourceManager.cancelSourceOfflineCache(sourceID: source.id)
                stopCachingSource = nil
            }
            Button("cancel", role: .cancel) { stopCachingSource = nil }
        } message: {
            Text("source_cache_stop_message")
        }
        .contextMenu {
            sourceCardMenu(
                source,
                dirs: dirs,
                hasPlayableSongs: hasPlayableSongs,
                cachePresentation: cachePresentation
            )
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { // 删除可能只弹提示、不删行:不用 destructive(#475)
            Button { requestDelete(source) } label: { Label("delete", systemImage: "trash") }.tint(.red)
            if source.id != AppleMusicLibraryService.systemSourceID {
                Button { editingSource = source } label: { Label("edit", systemImage: "pencil") }.tint(.orange)
                Button { diagnosingSource = source } label: { Label("source_diagnostics_short", systemImage: "stethoscope") }.tint(.blue)
            }
            Button {
                toggleSourceEnabled(source)
            } label: {
                Label(
                    source.isEnabled ? String(localized: "disable") : String(localized: "enable"),
                    systemImage: source.isEnabled ? "eye.slash" : "eye"
                )
            }
            .tint(source.isEnabled ? .gray : .green)
        }
    }

    private func sourceCardOpenHint(for source: MusicSource) -> LocalizedStringKey {
        if SourceFileBrowserPolicy.browsesFiles(source.type) { return "source_card_open_files" }
        if source.type == .appleMusic { return "source_card_open_library" }
        return "source_card_open_manage"
    }

    /// 一条浅底的数字:歌曲数,加上这类源最用得上的一两项。自动刷新挪到了底下的胶囊上。
    @ViewBuilder
    private func sourceCardMetrics(_ source: MusicSource, dirs: [String]) -> some View {
        HStack(alignment: .center, spacing: 0) {
            SourceSongCountMetric(sourceID: source.id, settledCount: source.songCount)
            SourceMetricSeparator()
            if source.type == .appleMusic {
                SourceMetricTile(
                    value: appleMusicLastSyncedAt.map(SourceDateText.relative) ?? "—",
                    label: String(localized: "source_card_metric_last_sync"),
                    alignment: .center
                )
            } else {
                if SourceFileBrowserPolicy.browsesFiles(source.type),
                   !source.type.usesExternalFilePicker {
                    SourceMetricTile(
                        value: sourceCardDirectoryCount(dirs, wholeSource: source.type.scansEntireLibrary),
                        label: String(localized: "source_card_metric_folders"),
                        alignment: .center
                    )
                    SourceMetricSeparator()
                }
                SourceMetricTile(
                    value: sourceSizes[source.id].map(SourceByteText.string) ?? "—",
                    label: String(localized: "source_card_metric_storage"),
                    alignment: .center
                )
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        .background(
            Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    private func sourceCardDirectoryCount(_ dirs: [String], wholeSource: Bool) -> String {
        if wholeSource || dirs.contains(where: SourceDirectorySelectionPolicy.isRootPath) {
            return String(localized: "source_card_metric_all_folders")
        }
        return dirs.isEmpty ? "—" : dirs.count.formatted()
    }

    private var appleMusicLastSyncedAt: Date? {
        if case .done(_, let at) = appleMusicLibrary.state { return at }
        return appleMusicLibrary.syncHistory.previousCompletedAt
    }

    /// 底部:一行状态,右边是自动刷新和主按钮两颗胶囊。出错、扫描、下载时状态就是它们。
    /// 辅助功能大字号时胶囊换到状态下面一行。
    @ViewBuilder
    private func sourceCardFooter(_ source: MusicSource, dirs: [String], isSourceCaching: Bool) -> some View {
        SourceScanStateReader(sourceID: source.id) { scanning in
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    sourceCardStatus(source, dirs: dirs, scanning: scanning, isSourceCaching: isSourceCaching)
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        sourceCardActions(source, dirs: dirs, scanning: scanning)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    sourceCardStatus(source, dirs: dirs, scanning: scanning, isSourceCaching: isSourceCaching)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    sourceCardActions(source, dirs: dirs, scanning: scanning)
                }
            }
        }
    }

    @ViewBuilder
    private func sourceCardActions(
        _ source: MusicSource,
        dirs: [String],
        scanning: ScanService.ScanState?
    ) -> some View {
        if showsAutoRefreshCapsule(source, dirs: dirs) {
            SourceAutoRefreshCapsule(source: source)
        }
        sourceCardPrimaryAction(source, dirs: dirs, scanning: scanning)
    }

    /// 还没选目录时自动刷新无从谈起,先让人去选目录;Apple Music 不走这一套。
    private func showsAutoRefreshCapsule(_ source: MusicSource, dirs: [String]) -> Bool {
        guard AppServices.shared.serverCatalogAutoRefresh.supportsAutomaticRefresh(source),
              source.id != AppleMusicLibraryService.systemSourceID else { return false }
        if SourceFileBrowserPolicy.browsesFiles(source.type), !source.type.scansEntireLibrary {
            return !dirs.isEmpty
        }
        return true
    }

    @ViewBuilder
    private func sourceCardStatus(
        _ source: MusicSource,
        dirs: [String],
        scanning: ScanService.ScanState?,
        isSourceCaching: Bool
    ) -> some View {
        if let failure = scanning?.failureMessage, !failure.isEmpty {
            Label {
                Text(failure).lineLimit(2)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.caption)
            .foregroundStyle(.red)
        } else if let scan = scanning, scan.isScanning {
            VStack(alignment: .leading, spacing: 4) {
                if scan.totalCount > 0 {
                    ProgressView(value: min(scan.progress, 1.0)).tint(.accentColor)
                }
                HStack(spacing: 6) {
                    if scan.totalCount == 0 {
                        ProgressView().controlSize(.mini)
                    }
                    Text(scan.currentFile.isEmpty ? String(localized: "scanning") : scan.currentFile)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Group {
                        if scan.totalCount > 0 {
                            Text(verbatim: "\(scan.scannedCount)/\(scan.totalCount)")
                        } else {
                            Text(String(format: String(localized: "new_songs_added"), scan.addedCount))
                        }
                    }
                    .monospacedDigit()
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        } else if sourceManager.isSourceManuallyOffline(source) {
            Label("source_card_status_offline_mode", systemImage: "wifi.slash")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        } else if sourceManager.unreachablePlaybackSourceIDs.contains(source.id) {
            Label("source_card_status_unreachable", systemImage: "wifi.slash")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        } else if let message = scanning?.reconciliationMessage, !message.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(message).lineLimit(scanning?.pickedFilesRemovalCount == nil ? 2 : 3)
                } icon: {
                    Image(systemName: "checkmark.shield.fill")
                }
                .font(.caption)
                .foregroundStyle(.orange)
                if scanning?.pickedFilesRemovalCount != nil {
                    PickedFilesRemovalActions(sourceID: source.id)
                }
            }
        } else {
            sourceCardIdleStatus(source, dirs: dirs, isSourceCaching: isSourceCaching)
        }
    }

    @ViewBuilder
    private func sourceCardIdleStatus(_ source: MusicSource, dirs: [String], isSourceCaching: Bool) -> some View {
        if source.type == .appleMusic {
            // 设置搜索里搜 "Apple Music" 落到这儿 —— 授权与同步都在这张卡片和它点进去的那一页。
            Text(sourceCardSummary(source, dirs: dirs))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .settingsAnchor("sources.appleMusic")
        } else {
            sourceCardLocalOrCacheStatus(source, dirs: dirs, isSourceCaching: isSourceCaching)
        }
    }

    @ViewBuilder
    private func sourceCardLocalOrCacheStatus(_ source: MusicSource, dirs: [String], isSourceCaching: Bool) -> some View {
        #if os(iOS)
        if isManagedLocalImportSource(source),
           localImport.targetSourceID == source.id,
           let localImportProgress {
            localImportProgressView(localImportProgress)
        } else {
            sourceCardCacheOrSummary(source, dirs: dirs, isSourceCaching: isSourceCaching)
        }
        #else
        sourceCardCacheOrSummary(source, dirs: dirs, isSourceCaching: isSourceCaching)
        #endif
    }

    @ViewBuilder
    private func sourceCardCacheOrSummary(_ source: MusicSource, dirs: [String], isSourceCaching: Bool) -> some View {
        // 整源缓存的计数每下完一首就变,单独一小块去订阅,不让整张卡片跟着重建。
        SourceCacheTallyReader(sourceID: source.id) { tally, inFlightBytes in
            if let tally {
                sourceCacheProgressView(SourceCacheProgressState(tally: tally, inFlightBytes: inFlightBytes))
            } else if let progress = sourceCacheProgress(for: source, hasExplicitBatch: isSourceCaching) {
                sourceCacheProgressView(progress)
            } else {
                Text(sourceCardSummary(source, dirs: dirs))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func sourceCardSummary(_ source: MusicSource, dirs: [String]) -> String {
        if source.type == .appleMusic {
            switch appleMusic.authState {
            case .denied, .restricted:
                return String(localized: "settings_apple_music_denied")
            case .notDetermined, .authorized:
                switch appleMusicLibrary.state {
                case .idle: return String(localized: "apple_music_library_idle")
                case .syncing: return String(localized: "apple_music_library_syncing")
                case .failed(let message): return message
                case .done(let count, _):
                    return String(format: String(localized: "source_card_status_synced_format"), count)
                }
            }
        }
        if SourceFileBrowserPolicy.browsesFiles(source.type),
           !source.type.scansEntireLibrary,
           dirs.isEmpty {
            return String(localized: source.type.usesExternalFilePicker ? "gdrive_status_no_files" : "source_card_status_no_directories")
        }
        guard let lastScannedAt = source.lastScannedAt else {
            return String(localized: "source_card_status_never_scanned")
        }
        return String(
            format: String(localized: "source_card_status_last_scan_format"),
            SourceDateText.relative(lastScannedAt)
        )
    }

    /// 每张卡片只有一个主按钮:选目录、扫描、导入或同步。出错时换成体检。
    @ViewBuilder
    private func sourceCardPrimaryAction(
        _ source: MusicSource,
        dirs: [String],
        scanning: ScanService.ScanState?
    ) -> some View {
        if let failure = scanning?.failureMessage, !failure.isEmpty,
           source.id != AppleMusicLibraryService.systemSourceID {
            if source.type == .synologyAudioStation {
                // 设备令牌失效后后台登录会卡在两步验证上,只有这里能再输一次验证码。
                sourceFooterButton("audio_station_sign_in", systemImage: "person.badge.key", prominence: .accent) {
                    connectingSource = source
                }
            } else {
                sourceFooterButton("source_diagnostics_short", systemImage: "stethoscope", prominence: .neutral) {
                    diagnosingSource = source
                }
            }
        } else if source.type == .appleMusic {
            if appleMusic.authState == .authorized {
                sourceFooterButton(
                    "source_card_sync",
                    systemImage: "arrow.triangle.2.circlepath",
                    prominence: .success,
                    isLoading: isAppleMusicSyncing,
                    isDisabled: isAppleMusicSyncing || !source.isEnabled
                ) {
                    appleMusicLibrary.sync()
                }
            } else {
                appleMusicAuthorizationButton
            }
        } else if isManagedLocalImportSource(source) {
            #if os(iOS)
            sourceFooterButton(
                "source_card_import",
                systemImage: "square.and.arrow.down.on.square",
                prominence: .accent,
                isLoading: localImport.targetSourceID == source.id && localImportProgress != nil,
                isDisabled: localImportProgress != nil
            ) {
                presentExistingLocalImport(for: source)
            }
            #endif
        } else if SourceFileBrowserPolicy.browsesFiles(source.type),
                  !source.type.scansEntireLibrary,
                  dirs.isEmpty {
            sourceFooterButton(
                source.type.usesExternalFilePicker ? "gdrive_choose_files" : "source_files_choose_directories",
                systemImage: source.type.usesExternalFilePicker ? "doc.badge.plus" : "folder.badge.plus",
                prominence: .accent
            ) {
                openForDirectorySelection(source)
            }
        } else {
            let isScanning = scanning?.isScanning == true
            let isManuallyOffline = sourceManager.isSourceManuallyOffline(source)
            sourceFooterButton(
                isScanning ? "scanning" : (scanning?.canResume == true ? "resume_scan" : "source_incremental_scan"),
                systemImage: scanning?.canResume == true ? "arrow.clockwise.circle" : "waveform.badge.magnifyingglass",
                prominence: .success,
                isLoading: isScanning,
                isDisabled: isScanning || !source.isEnabled || isManuallyOffline
            ) {
                startSourceScan(source)
            }
        }
    }

    /// 底部那颗胶囊按钮:按内容收窄,不撑满一行。
    private func sourceFooterButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        prominence: SourceActionProminence,
        isLoading: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            SourceCardCapsuleLabel(
                title: Text(title),
                systemImage: systemImage,
                prominence: prominence,
                isLoading: isLoading
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled && !isLoading ? 0.55 : 1)
    }

    /// 长按卡片:常用的三个排一行,其余分段,删除单独放最后。
    @ViewBuilder
    private func sourceCardMenu(
        _ source: MusicSource,
        dirs: [String],
        hasPlayableSongs: Bool,
        cachePresentation: SourceCacheActivityPresentation
    ) -> some View {
        // Apple Music 没有 edit / diagnose 概念 ── 两者都依赖 connector。
        // 但它跟其它音乐源一样可以移除:移除即取消授权同步并清掉同步产物。
        let isSystemSource = source.id == AppleMusicLibraryService.systemSourceID
        if isSystemSource {
            sourceEnableToggleButton(source)
        } else {
            PMMenuQuickActions {
                Button { editingSource = source } label: { Label("edit", systemImage: "pencil") }
                Button { diagnosingSource = source } label: { Label("source_diagnostics_short", systemImage: "stethoscope") }
                sourceEnableToggleButton(source)
            }
        }

        Section {
            if OfflineModeState.supportsOfflineMode(for: source.type) {
                let isGlobal = sourceManager.isGlobalOfflineMode
                let isOffline = sourceManager.isSourceManuallyOffline(source)
                Button {
                    if isGlobal {
                        sourceManager.setGlobalOfflineMode(false)
                    } else {
                        sourceManager.setSourceManuallyOffline(!isOffline, sourceID: source.id)
                    }
                } label: {
                    Label(
                        isGlobal
                            ? String(localized: "offline_mode_turn_off_global")
                            : String(localized: isOffline ? "offline_mode_disable_source" : "offline_mode_enable_source"),
                        systemImage: isOffline ? "wifi" : "wifi.slash"
                    )
                }
            }
            if hasPlayableSongs {
                Button { browsingFoldersSource = source } label: {
                    Label("library_browse_folder", systemImage: "folder")
                }
            }
            if !isSystemSource, !source.type.scansEntireLibrary, SourceFileBrowserPolicy.browsesFiles(source.type) {
                Button { openForDirectorySelection(source) } label: {
                    Label(
                        source.type.usesExternalFilePicker ? "gdrive_choose_files" : "manage_dirs",
                        systemImage: source.type.usesExternalFilePicker ? "doc.badge.plus" : "folder.badge.gear"
                    )
                }
            }
            if source.type == .synologyAudioStation {
                Button { connectingSource = source } label: {
                    Label("audio_station_sign_in", systemImage: "person.badge.key")
                }
            }
            if !isSystemSource, source.type.scansEntireLibrary || !dirs.isEmpty {
                Button {
                    startSourceScan(source, mode: .deep)
                } label: {
                    Label("source_full_scan", systemImage: "arrow.triangle.2.circlepath.circle")
                }
                // 长按菜单是独立宿主, 不往里塞读 `@Environment` 的子视图;
                // 这份集合只在"开始扫/扫完"时翻面, 读它不会把卡片拖进
                // 每帧进度的重算里。
                .disabled(scanService.scanningSourceIDs.contains(source.id))
            }
            if !isSystemSource, hasPlayableSongs {
                sourceCacheMenuButton(source, cachePresentation: cachePresentation)
            }
        }

        // 破坏性动作单独成段落在最后。
        Section {
            Button(role: .destructive) { requestDelete(source) } label: { Label("delete", systemImage: "trash") }
        }
    }

    /// 「全部下载」。整源下载跑着时变成「停止下载」,点了问一句(#313)。
    @ViewBuilder
    private func sourceCacheMenuButton(_ source: MusicSource, cachePresentation: SourceCacheActivityPresentation) -> some View {
        let canStop = cachePresentation.isCachingCurrentSource
            && sourceManager.activeOfflineSourceCacheSourceIDs.contains(source.id)
        if canStop {
            Button(role: .destructive) { stopCachingSource = source } label: {
                Label("source_cache_stop_action", systemImage: "stop.circle")
            }
        } else {
            Button {
                presentCacheConfirmation(for: source, songs: playableSongs(for: source))
            } label: {
                Label("source_cache_all_confirm", systemImage: "arrow.down.circle")
            }
            .disabled(cachePresentation.isCurrentSourceBusy || cachePresentation.isBlockedByAnotherSource)
        }
    }

    /// 长按菜单里的「禁用/启用」。横排和退回来的普通行都要它，所以抽出来一份。
    @ViewBuilder
    private func sourceEnableToggleButton(_ source: MusicSource) -> some View {
        Button {
            toggleSourceEnabled(source)
        } label: {
            Label(
                source.isEnabled ? String(localized: "disable") : String(localized: "enable"),
                systemImage: source.isEnabled ? "eye.slash" : "eye"
            )
        }
    }

    // MARK: - Apple Music 同步

    private var isAppleMusicSyncing: Bool {
        if case .syncing = appleMusicLibrary.state { return true }
        return false
    }

    /// 未授权时顶替同步按钮。添加这个源时已经过过一次授权, 会走到这里的是事后
    /// 在系统设置里撤回了授权的人 —— 留一个点了只会失败的"同步"没有意义, 直接
    /// 把授权要回来。`.notDetermined` 还能就地弹系统授权框; 被拒或被屏幕使用
    /// 时间 / MDM 限制的, app 内再问系统也不会再弹, 只能送去系统设置。
    @ViewBuilder
    private var appleMusicAuthorizationButton: some View {
        switch appleMusic.authState {
        case .notDetermined:
            sourceFooterButton(
                "settings_apple_music_connect",
                systemImage: "applelogo",
                prominence: .accent,
                isLoading: isAuthorizingAppleMusic,
                isDisabled: isAuthorizingAppleMusic
            ) {
                isAuthorizingAppleMusic = true
                Task { @MainActor in
                    await appleMusic.requestAuthorization()
                    isAuthorizingAppleMusic = false
                    guard appleMusic.authState == .authorized else { return }
                    appleMusicLibrary.sync()
                }
            }
        case .denied, .restricted:
            sourceFooterButton(
                "open_system_settings",
                systemImage: "gear",
                prominence: .accent
            ) {
                openAppleMusicPrivacySettings()
            }
        case .authorized:
            EmptyView()
        }
    }

    private func openAppleMusicPrivacySettings() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #elseif os(macOS)
        // 系统设置 → 隐私与安全性 → 媒体与 Apple Music。
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media"
        ) else { return }
        NSWorkspace.shared.open(url)
        #endif
    }

    // MARK: - Helpers

    #if os(iOS)
    private func presentExistingLocalImport(for source: MusicSource) {
        guard localImportProgress == nil else { return }
        localImportTargetSource = currentSource(for: source)
        sourceAlert = nil
        showExistingLocalFileImporter = true
    }

    private func handleExistingLocalImport(_ result: Result<[URL], Error>) {
        showExistingLocalFileImporter = false
        switch result {
        case .success(let urls):
            guard !urls.isEmpty, let source = localImportTargetSource else { return }
            startExistingLocalImport(urls, for: currentSource(for: source))
        case .failure(let error):
            sourceAlert = .localImport(SourceLocalImportAlert(
                title: String(localized: "local_import_err_title"),
                message: error.localizedDescription
            ))
        }
    }

    private func startExistingLocalImport(_ urls: [URL], for source: MusicSource) {
        sourceAlert = nil
        let target = currentSource(for: source)
        localImportTargetSource = target
        let scanService = scanService
        let sourceManager = sourceManager
        let library = library
        let sourceStore = sourceStore
        let scraperService = scraperService
        localImport.start(urls, sourceID: target.id) { _ in
            // 拷完就扫, 不靠这一页还在。
            let scanSource = sourceStore.source(id: target.id) ?? target
            scanService.scanSource(
                scanSource,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService
            )
        }
    }

    private var localImport: ExistingLocalImportCoordinator { .shared }

    private var localImportProgress: LocalImportService.CopyProgress? {
        localImport.progress
    }

    /// 拷完时这一页不在的, 回来时补这一次; 给过就不再弹。
    private func presentLocalImportOutcomeIfNeeded() {
        guard canPresentLocalImportOutcome,
              let outcome = localImport.takeUnannouncedOutcome() else { return }
        if outcome.copied == 0 {
            sourceAlert = .localImport(SourceLocalImportAlert(
                title: localImportFailureTitle(outcome),
                message: localImportFailureMessage(outcome)
            ))
        } else if outcome.skipped > 0 {
            sourceAlert = .localImport(SourceLocalImportAlert(
                title: String(localized: "local_import_partial_title"),
                message: localImportCompletionMessage(outcome)
            ))
        }
    }

    @ViewBuilder
    private func localImportProgressView(_ progress: LocalImportService.CopyProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
                    .tint(.accentColor)
            } else {
                ProgressView()
                    .tint(.accentColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Text(localImportProgressMessage(progress))
                    .lineLimit(1)
                Spacer()
                if progress.total > 0 {
                    Text("\(progress.processed)/\(progress.total)")
                        .monospacedDigit()
                }
                Button("cancel") {
                    cancelExistingLocalImport()
                }
                .buttonStyle(.borderless)
                .disabled(progress.phase == .cancelling || progress.phase == .cancelled)
                .accessibilityIdentifier("existingLocalImport.cancel")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if !progress.currentFileName.isEmpty {
                Text(progress.currentFileName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func localImportProgressMessage(_ progress: LocalImportService.CopyProgress) -> String {
        switch progress.phase {
        case .discovering:
            return String(localized: "local_import_progress_discovering")
        case .indexing:
            return String(localized: "local_import_progress_indexing")
        case .copying:
            if progress.total > 0 {
                let base = String(
                    format: String(localized: "local_import_progress_copying_format"),
                    progress.processed,
                    progress.total,
                    progress.copied,
                    progress.duplicateSkipped
                )
                return base + " · " + String(
                    format: String(localized: "local_import_progress_failed_format"),
                    progress.failed
                )
            }
            return String(localized: "local_import_progress_preparing")
        case .validating:
            return String(localized: "local_import_progress_validating")
        case .committing:
            return String(localized: "local_import_progress_committing")
        case .cancelling:
            return String(localized: "local_import_progress_cancelling")
        case .finished:
            return String(localized: "local_import_progress_finishing")
        case .cancelled:
            return String(localized: "local_import_cancelled")
        }
    }

    private func localImportCompletionMessage(_ result: LocalImportService.CopyResult) -> String {
        var message = String(
            format: String(localized: "local_import_done_message_format"),
            result.copied,
            result.duplicateSkipped
        )
        message += "\n" + String(
            format: String(localized: "local_import_failed_count_format"),
            result.failed
        )
        if let firstFailure = result.failures.first {
            message += "\n" + String(
                format: String(localized: "local_import_failure_reason_format"),
                localImportFailureDescription(firstFailure)
            )
            if localImportNeedsProviderHint(firstFailure.reason) {
                message += "\n" + String(localized: "local_import_provider_hint")
            }
        }
        return message
    }

    private func localImportFailureMessage(_ result: LocalImportService.CopyResult) -> String {
        let attempted = max(result.discovered, result.skipped)
        // 网盘把后端错误响应当文件内容交出来(而非占位): 用更精准的文案直接引导内置云盘源。
        if result.copied == 0,
           let errFailure = result.failures.first(where: { $0.reason == .providerReturnedError }) {
            return String(
                format: String(localized: "local_import_provider_error_message_format"),
                attempted,
                result.skipped,
                localImportFailureDescription(errFailure)
            )
        }
        if let firstFailure = result.failures.first,
           localImportIsProviderOnlyFailure(result) {
            return String(
                format: String(localized: "local_import_provider_failure_message_format"),
                attempted,
                result.skipped,
                localImportFailureDescription(firstFailure)
            )
        }

        var message = String(
            format: String(localized: "local_import_none_added_message_format"),
            attempted,
            result.skipped
        )
        guard let firstFailure = result.failures.first else {
            return message
        }
        message += "\n" + String(
            format: String(localized: "local_import_failure_reason_format"),
            localImportFailureDescription(firstFailure)
        )
        if localImportNeedsProviderHint(firstFailure.reason) {
            message += "\n" + String(localized: "local_import_provider_hint")
        }
        return message
    }

    private func localImportFailureTitle(_ result: LocalImportService.CopyResult) -> String {
        if result.copied == 0,
           result.failures.contains(where: { $0.reason == .providerReturnedError }) {
            return String(localized: "local_import_provider_error_title")
        }
        if localImportIsProviderOnlyFailure(result) {
            return String(localized: "local_import_provider_title")
        }
        return String(localized: "local_import_err_title")
    }

    private func localImportIsProviderOnlyFailure(_ result: LocalImportService.CopyResult) -> Bool {
        result.copied == 0 && result.failures.contains { localImportNeedsProviderHint($0.reason) }
    }

    private func localImportFailureDescription(_ failure: LocalImportService.CopyFailure) -> String {
        var reason = localImportReasonText(failure.reason)
        if failure.reason == .invalidAudioFile || failure.reason == .providerReturnedError,
           let detail = failure.detail,
           !detail.isEmpty {
            reason += " (\(detail))"
        }
        return String(
            format: String(localized: "local_import_failure_item_format"),
            failure.fileName,
            reason
        )
    }

    private func localImportReasonText(_ reason: LocalImportService.FailureReason) -> String {
        switch reason {
        case .unsupportedFormat:
            return String(localized: "local_import_reason_unsupported")
        case .notFound:
            return String(localized: "local_import_reason_not_found")
        case .permissionDenied:
            return String(localized: "local_import_reason_permission")
        case .notEnoughSpace:
            return String(localized: "local_import_reason_space")
        case .coordinatedReadFailed:
            return String(localized: "local_import_reason_provider")
        case .invalidAudioFile:
            return String(localized: "local_import_reason_invalid_audio")
        case .providerReturnedError:
            return String(localized: "local_import_reason_provider_error")
        case .databaseFailed:
            return String(localized: "local_import_reason_database")
        case .copyFailed:
            return String(localized: "local_import_reason_copy")
        }
    }

    private func localImportNeedsProviderHint(_ reason: LocalImportService.FailureReason) -> Bool {
        switch reason {
        case .coordinatedReadFailed, .invalidAudioFile, .providerReturnedError:
            return true
        case .unsupportedFormat, .notFound, .permissionDenied, .notEnoughSpace, .databaseFailed, .copyFailed:
            return false
        }
    }

    private func cancelExistingLocalImport() {
        localImport.cancel()
    }
    #endif

    private var sources: [MusicSource] {
        // 排除正处于"撤销倒计时"被乐观隐藏的源(尚未真正删除)。
        sourceStore.sources.filter { !optimisticallyHiddenIDs.contains($0.id) }
    }

    private func playableSongs(for source: MusicSource) -> SourceCacheSongs {
        SourceCacheSongs.forSource(source.id, library: library)
    }

    private func presentCacheConfirmation(for source: MusicSource, songs: SourceCacheSongs) {
        if let trustTarget = explicitHTTPTrustTarget(for: source),
           !SSLTrustStore.shared.allowsInsecureHTTP(domain: trustTarget) {
            Task { @MainActor in
                guard await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: trustTarget) else {
                    return
                }
                presentCacheConfirmation(for: source, songs: songs)
            }
            return
        }
        cachePreparationTask?.cancel()
        preparingCacheSourceID = source.id
        cachePreparationTask = Task { @MainActor in
            // 在后台成批探测,结果不往逐首状态表里留(原来为整源每首留一份状态与歌曲副本)。
            let prepared = await songs.prepared(library: library, sourceManager: sourceManager)
            guard !Task.isCancelled, preparingCacheSourceID == source.id else { return }
            preparingCacheSourceID = nil
            cachePreparationTask = nil
            // 模型不在内存里而目录答不出(nil):不弹确认框,什么都不下。
            guard let prepared else { return }
            sourceAlert = .confirm(SourceCacheRequest(source: source, songs: prepared.songs, estimate: prepared.estimate))
        }
    }

    private func startSourceScan(
        _ source: MusicSource,
        mode: SourceSyncMode = .automatic
    ) {
        if let trustTarget = explicitHTTPTrustTarget(for: source),
           !SSLTrustStore.shared.allowsInsecureHTTP(domain: trustTarget) {
            Task { @MainActor in
                guard await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: trustTarget) else {
                    return
                }
                startSourceScan(source, mode: mode)
            }
            return
        }
        scanService.scanSource(
            source,
            mode: mode,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func explicitHTTPTrustTarget(for source: MusicSource) -> String? {
        let routedSources: [MusicSource]
        if source.connectionConfiguration != nil {
            routedSources = source.connectionCandidates.map {
                source.applyingConnectionCandidate($0)
            }
        } else {
            routedSources = [source]
        }

        for routedSource in routedSources {
            let usesHTTP: Bool
            switch routedSource.type {
            case .synology, .synologyAudioStation:
                usesHTTP = routedSource.effectiveSynologyConnectionMode == .address
            case .qnap, .ugreen, .fnos, .webdav, .s3,
                 .jellyfin, .emby, .plex,
                 .subsonic, .navidrome, .airsonic, .gonic, .zspace,
                 .daoliyu, .audiobookshelf, .tingReader:
                usesHTTP = true
            case .fnMusic:
                usesHTTP = routedSource.effectiveFnMusicConnectionMode == .address
            default:
                usesHTTP = false
            }
            guard usesHTTP,
                  let url = NetworkURLBuilder.baseURL(
                      host: routedSource.host ?? "",
                      scheme: routedSource.useSsl ? "https" : "http",
                      port: routedSource.port
                  ),
                  TrustedHTTPTransport.requiresPlainSocket(for: url),
                  let target = TrustedHTTPTransport.trustTarget(for: url),
                  !SSLTrustStore.shared.allowsInsecureHTTP(domain: target) else {
                continue
            }
            return target
        }
        return nil
    }

    private func startCaching(_ request: SourceCacheRequest) {
        let run = SourceCacheRun(
            sourceID: request.source.id,
            sourceName: request.source.name,
            songs: request.songs,
            estimate: request.estimate
        )
        activeCacheRun = run

        Task { @MainActor in
            let result = await request.songs.download(
                sourceID: request.source.id,
                sourceName: request.source.name,
                sourceManager: sourceManager
            )
            guard activeCacheRun?.id == run.id else { return }
            activeCacheRun = nil
            // 自己点了停止:没下完的不算失败,不弹「部分失败」。
            guard !result.wasCancelled else { return }
            sourceAlert = .completed(SourceCacheCompletion(
                sourceName: request.source.name,
                result: result
            ))
        }
    }

    private func sourceCacheProgress(
        for source: MusicSource,
        hasExplicitBatch: Bool
    ) -> SourceCacheProgressState? {
        // 整源缓存跑着时由 `SourceCacheTallyReader` 读 SourceManager 里这一轮的计数,走不到这里;
        // 这里只剩 SourceManager 登记这一轮之前的那一下:按确认时的估算给出起点,不逐首去查状态。
        // SourceManager 登记批次与这一轮的计数是同一步,有批次就有计数,`hasExplicitBatch` 时不会走到这里。
        if let run = activeCacheRun, run.sourceID == source.id {
            return sourceCacheProgress(estimate: run.estimate)
        }
        return nil
    }

    private func sourceCacheProgress(estimate: SourceCacheEstimate) -> SourceCacheProgressState {
        // 起点:已在本机的算完成,上次失败的算失败,还没开始下,下到的字节为 0。
        SourceCacheProgressState(
            handledCount: estimate.alreadyCachedCount + estimate.failedCount,
            completedCount: estimate.alreadyCachedCount,
            failedCount: estimate.failedCount,
            totalCount: estimate.totalCount,
            downloadedKnownBytes: 0,
            estimatedKnownBytes: estimate.knownBytes,
            unknownCount: estimate.unknownCount
        )
    }

    private func sourceCacheProgressView(_ progress: SourceCacheProgressState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: progress.fraction)
                .tint(.accentColor)
            HStack {
                Text(sourceCacheProgressMessage(for: progress))
                    .lineLimit(1)
                Spacer()
                Text("\(progress.completedCount)/\(progress.totalCount)")
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func sourceCacheProgressMessage(for progress: SourceCacheProgressState) -> String {
        // 断网时这一批停在原地等网络回来(见 `SourceManager.downloadForOfflineBatch`)。
        let network = NetworkMonitor.shared
        if network.hasDeterminedPath, !network.isReachable {
            return String(localized: "source_cache_waiting_network")
        }
        let downloadedSize = cacheSizeDescription(knownBytes: progress.downloadedKnownBytes, unknownCount: 0)
        let remainingSize = cacheSizeDescription(knownBytes: progress.remainingKnownBytes, unknownCount: progress.unknownCount)
        if progress.failedCount > 0 {
            return String(
                format: String(localized: "source_cache_progress_with_failed_format"),
                downloadedSize,
                remainingSize,
                progress.failedCount
            )
        }
        return String(
            format: String(localized: "source_cache_progress_format"),
            downloadedSize,
            remainingSize
        )
    }

    private func cacheConfirmationMessage(for request: SourceCacheRequest) -> String {
        let size = cacheSizeDescription(
            knownBytes: request.estimate.knownBytes,
            unknownCount: request.estimate.unknownCount
        )

        if request.estimate.alreadyCachedCount > 0 {
            return String(
                format: String(localized: "source_cache_all_message_with_cached_format"),
                request.source.name,
                request.estimate.totalCount,
                size,
                request.estimate.alreadyCachedCount
            )
        }

        return String(
            format: String(localized: "source_cache_all_message_format"),
            request.source.name,
            request.estimate.totalCount,
            size
        )
    }

    private func cacheCompletionTitle(for completion: SourceCacheCompletion) -> String {
        if completion.result.succeeded {
            return String(localized: "source_cache_success_title")
        }
        if completion.result.stopReason != nil {
            return String(localized: "source_cache_stopped_title")
        }
        if completion.result.completedCount == 0 {
            return String(localized: "source_cache_failed_title")
        }
        return String(localized: "source_cache_partial_title")
    }

    private func cacheCompletionMessage(for completion: SourceCacheCompletion) -> String {
        let size = cacheSizeDescription(knownBytes: completion.result.byteCount, unknownCount: 0)
        if completion.result.succeeded {
            return String(
                format: String(localized: "source_cache_success_message_format"),
                completion.sourceName,
                completion.result.completedCount,
                completion.result.requestedCount,
                size
            )
        }

        if let stopReason = completion.result.stopReason {
            let format = switch stopReason {
            case .insufficientStorage: String(localized: "source_cache_stopped_storage_format")
            case .networkUnavailable: String(localized: "source_cache_stopped_network_format")
            case .sourceUnreachable: String(localized: "source_cache_stopped_unreachable_format")
            case .sourceAuthentication: String(localized: "source_cache_stopped_auth_format")
            }
            return String(
                format: format,
                completion.sourceName,
                completion.result.completedCount,
                completion.result.requestedCount,
                size
            )
        }

        let message = String(
            format: String(localized: "source_cache_partial_message_format"),
            completion.sourceName,
            completion.result.completedCount,
            completion.result.requestedCount,
            completion.result.failedCount,
            size
        )
        guard let reasons = cacheFailureReasons(completion.result.failureCounts) else { return message }
        return message + "\n" + reasons
    }

    /// 「失败原因：3 首连不上或超时、1 首服务器报错或文件已不在。」没有失败时为 nil。
    private func cacheFailureReasons(_ counts: [OfflineBatchFailureCategory: Int]) -> String? {
        let parts: [String] = OfflineBatchFailureCategory.allCases.compactMap { category in
            guard let count = counts[category], count > 0 else { return nil }
            let format = switch category {
            case .connectivity: String(localized: "source_cache_failure_connectivity_format")
            case .authentication: String(localized: "source_cache_failure_auth_format")
            case .accessDenied: String(localized: "source_cache_failure_denied_format")
            case .storage: String(localized: "source_cache_failure_storage_format")
            case .other: String(localized: "source_cache_failure_other_format")
            }
            return String(format: format, count)
        }
        guard !parts.isEmpty else { return nil }
        let joined = ListFormatter.localizedString(byJoining: parts)
        return String(format: String(localized: "source_cache_failure_reasons_format"), joined)
    }

    private func cacheSizeDescription(knownBytes: Int64, unknownCount: Int) -> String {
        let knownSize = ByteCountFormatter.string(fromByteCount: knownBytes, countStyle: .file)
        if knownBytes <= 0, unknownCount > 0 {
            return String(
                format: String(localized: "source_cache_size_unknown_only_format"),
                unknownCount
            )
        }
        if unknownCount > 0 {
            return String(
                format: String(localized: "source_cache_size_known_plus_unknown_format"),
                knownSize,
                unknownCount
            )
        }
        return knownSize
    }

    @ViewBuilder
    private func connectionSheet(
        for source: MusicSource,
        stagedDirectories: Binding<[String]>? = nil,
        onConfirm: ((Bool) -> Void)? = nil,
        onEditAddress: (() -> Void)? = nil
    ) -> some View {
        let persistedDirectories = Binding(
            get: { currentSource(for: source).scannedDirectories },
            set: { newDirs in
                updateSource(source.id) {
                    $0.extraConfig = MusicSource.encodeScannedDirectories(newDirs, into: $0.extraConfig, type: $0.type)
                }
            }
        )
        let selectedDirectories = stagedDirectories ?? persistedDirectories

        switch source.type {
        case .local:
            ContentUnavailableView(
                "local_import_title",
                systemImage: "folder.badge.plus",
                description: Text("local_import_section_footer")
            )
        case .synology, .synologyAudioStation:
            ConnectionFlowView(
                source: source,
                selectedDirectories: selectedDirectories,
                onDeviceTrustSaved: { remember, did in
                    guard let current = sourceStore.source(id: source.id),
                          current.rememberDevice != remember
                            || (!remember && current.deviceId != nil)
                            || (remember && did != nil && current.deviceId != did) else { return }
                    sourceStore.update(source.id) {
                        $0.rememberDevice = remember
                        if remember {
                            if let did { $0.deviceId = did }
                        } else {
                            $0.deviceId = nil
                        }
                    }
                    Task { await sourceManager.refreshConnector(for: source.id) }
                },
                onSessionReady: { api in
                    scanService.synologyAPIs[source.id] = api
                },
                onPasswordWillChange: {
                    do {
                        try sourceManager.credentialsWillChange(for: source.id)
                        return true
                    } catch {
                        plog("⚠️ Synology credential revision could not be persisted source=\(source.id.prefix(8))… error=\(error.localizedDescription)")
                        return false
                    }
                },
                onPasswordSaveUncertain: {
                    sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
                },
                onPasswordSaved: {
                    do {
                        try sourceManager.credentialsDidChange(for: source.id)
                        await sourceManager.refreshConnector(for: source.id, force: true)
                        return true
                    } catch {
                        sourceManager.credentialsChangeOutcomeUncertain(for: source.id)
                        plog("⚠️ Synology credential transition could not commit source=\(source.id.prefix(8))… error=\(error.localizedDescription)")
                        return false
                    }
                },
                onEditAddress: onEditAddress,
                onAudioStationReady: {
                    // 先让连接器按刚存下的设备令牌重建,再扫描整库。
                    Task { @MainActor in
                        await sourceManager.refreshConnector(for: source.id)
                        startSourceScan(currentSource(for: source))
                    }
                }
            )
        case .smb:
            SMBBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onConfirm: onConfirm,
                onEditAddress: onEditAddress
            )
        case .webdav, .infiniCloud:
            WebDAVBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onConfirm: onConfirm,
                onEditAddress: onEditAddress
            )
        case .ftp:
            FTPBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .sftp:
            SFTPBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .nfs:
            NFSBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .upnp:
            // UPnP 的源是发现出来的设备, 没有一条可以改的地址, 所以不给
            // 「修改地址」的出口。
            UPnPBrowserView(source: source, selectedDirectories: selectedDirectories)
        case .qnap, .ugreen, .fnos, .s3:
            // Connector-driven sources: extraConfig holds the scanned-directory
            // list (S3 keeps its region alongside, transparently handled by the
            // S3-aware binding above), so the generic connector browser drives
            // selection/scan the same way SMB/WebDAV/FTP do.
            ConnectorDirectoryBrowserView(
                source: source,
                connector: sourceManager.connector(for: source),
                selectedDirectories: selectedDirectories,
                onEditAddress: onEditAddress
            )
        case .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox, .drime, .pan115, .pan123,
             .guangya, .pcloud:
            CloudDriveConnectionView(
                source: source,
                selectedDirectories: selectedDirectories,
                onFilesPicked: source.type.usesExternalFilePicker ? {
                    // 选完文件按改了扫描目录的路子扫:停掉正在跑的、丢掉旧断点、完整扫一遍。
                    cancelDirectorySelectionSession()
                    Task {
                        await scanService.scanAfterPickedFilesChange(
                            sourceID: source.id,
                            sourceManager: sourceManager,
                            library: library,
                            sourceStore: sourceStore,
                            scraperService: scraperService
                        )
                    }
                } : nil
            )
        default:
            ContentUnavailableView(
                "connection_failed",
                systemImage: "externaldrive.badge.exclamationmark",
                description: Text("save_then_connect_hint")
            )
        }
    }

    private var groupedSources: [(SourceCategory, [MusicSource])] {
        let grouped = Dictionary(grouping: sources) { $0.type.category }
        return SourceCategory.allCases.compactMap { cat in
            guard let items = grouped[cat], !items.isEmpty else { return nil }
            return (cat, SourceCardPresentationPolicy.keepingSameTypeTogether(items))
        }
    }

    /// 卡片上的「选择目录」「管理目录」:能在文件页里就地勾的源直接进文件页勾选,其余仍弹连接页。
    private func openForDirectorySelection(_ source: MusicSource) {
        guard SourceFolderPage.canEditScope(source) else {
            connectingSource = source
            return
        }
        openedSource = SourceDetailRoute(source: source, startsScopeEditing: true)
    }

    /// 「已包含」目录行上的「立即扫描此目录」(见 `DirectoryRescanAction`)。
    private func directoryRescanAction(for source: MusicSource) -> DirectoryRescanAction? {
        DirectoryRescanAction.forSavedSource(
            source,
            directoriesWhenOpened: {
                directorySelectionSession?.sourceID == source.id
                    ? directorySelectionSession?.previousDirectories
                    : nil
            },
            scanService: scanService,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func beginDirectorySelectionSession(for source: MusicSource) {
        guard directorySelectionSession?.sourceID != source.id else { return }
        directorySelectionSession = SourceDirectorySelectionSession(
            sourceID: source.id,
            previousDirectories: currentSource(for: source).scannedDirectories
        )
    }

    private func finishDirectorySelectionSession() {
        guard let session = directorySelectionSession else { return }
        directorySelectionSession = nil
        scanService.scanAfterDirectorySelectionChange(
            sourceID: session.sourceID,
            previousDirectories: session.previousDirectories,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    private func cancelDirectorySelectionSession() {
        directorySelectionSession = nil
    }

    /// 连接失败页的「修改地址」: 记下目标再关掉连接 sheet。这里不能直接呈现编辑
    /// 表单 —— 同一个视图上两个 sheet 不能一个还没关完另一个就开, 否则后者会被
    /// 系统丢掉。真正的呈现放在 finishConnectionSheet 里。
    private func requestAddressEdit(for source: MusicSource) {
        pendingAddressEditSource = currentSource(for: source)
        connectingSource = nil
    }

    private func finishConnectionSheet() {
        finishDirectorySelectionSession()
        guard let pending = pendingAddressEditSource else { return }
        pendingAddressEditSource = nil
        editingSource = currentSource(for: pending)
    }

    #if os(iOS)
    /// 启动时找到的没填完的表单: 新建的走正常的添加流程(选类型页直接打开那一种),
    /// 编辑的直接打开那个源的编辑页。源已经不在了, 草稿也就没用了。
    private func presentRestoredDraft() {
        guard let restored = AddSourceDraftRestoration.shared.take() else { return }
        if let sourceID = restored.draft.editingSourceID {
            guard let source = sourceStore.source(id: sourceID), !source.isDeleted else {
                AddSourceDraftStore.clear()
                return
            }
            restoredEditingDraft = restored
            editingSource = source
        } else {
            restoredNewSourceDraft = restored
            showAddSource = true
        }
    }
    #endif

    private func toggleSourceEnabled(_ source: MusicSource) {
        let current = currentSource(for: source)
        let enabled = !current.isEnabled
        if !enabled {
            pauseBackgroundWork(for: current.id)
        }
        // 改源会同步发出源变更通知,曲库的可见内容由 AppServices 在后台重算;Apple Music
        // 同步的开停和回填都看曲库里的停用集合,也由它等落地之后再处理。
        // 启用 / 停用只作用于这台设备,不经 iCloud 带到别的设备上。
        sourceStore.setEnabledOnThisDevice(current.id, enabled)
    }

    /// 撤销提示条的来源键:每个源一条。新删一个源时它顶掉上一条(原地换内容),
    /// 上一个源的删除照旧在自己的倒计时到点时落地。
    private func undoToastKey(_ sourceID: String) -> String {
        "sources.undoDelete.\(sourceID)"
    }

    /// 删除源(带撤销): 先把卡片乐观隐藏并弹底部撤销条, 延迟数秒后才真正落地
    /// 删除。窗口内点撤销 = 取消尚未执行的删除、卡片滑回, 数据完好(不靠软删
    /// 恢复, 因为 deleteSource 会移歌/移 connector 且 restore 不重扫)。
    private func requestDelete(_ source: MusicSource) {
        #if os(iOS)
        if isManagedLocalImportSource(source) {
            sourceAlert = .managedCopyRemoval(source)
            return
        }
        #endif
        // 移除 Apple Music 会一并删掉同步进来的歌和镜像歌单, 先说清楚再删。
        if source.id == AppleMusicLibraryService.systemSourceID {
            sourceAlert = .appleMusicRemoval(source)
            return
        }
        scheduleDelete(source)
    }

    private func scheduleDelete(_ source: MusicSource) {
        // 同源若已有未落地删除, 先落地旧的再开新窗口。
        if pendingDeleteTasks[source.id] != nil { commitPendingDelete(source.id) }
        pmWithAnimation(.list) {
            optimisticallyHiddenIDs.insert(source.id)
        }
        let id = source.id
        // 倒计时由下面的删除任务管(到点落地时撤掉提示条),提示条自己不计时。
        undoToasts.show(PMToastItem(
            key: undoToastKey(id),
            message: String(format: String(localized: "source_deleted_toast"), source.name),
            systemImage: "trash",
            tint: Color.secondary,
            duration: nil,
            action: PMToastItem.Action(title: String(localized: "undo")) { undoDelete(id) }
        ))
        let task = Task {
            try? await Task.sleep(for: .seconds(4))
            if Task.isCancelled { return }
            await MainActor.run { commitPendingDelete(id) }
        }
        pendingDeleteTasks[id] = task
    }

    /// 撤销倒计时到期 → 真正删除。
    private func commitPendingDelete(_ id: String) {
        pendingDeleteTasks[id]?.cancel()
        pendingDeleteTasks[id] = nil
        if let source = sourceStore.source(id: id) { deleteSource(source) }
        pmWithAnimation(.list) {
            optimisticallyHiddenIDs.remove(id)
        }
        undoToasts.dismiss(key: undoToastKey(id))
    }

    /// 用户点撤销 → 取消尚未执行的删除, 卡片恢复显示。
    private func undoDelete(_ id: String) {
        pendingDeleteTasks[id]?.cancel()
        pendingDeleteTasks[id] = nil
        pmWithAnimation(.list) {
            optimisticallyHiddenIDs.remove(id)
        }
        undoToasts.dismiss(key: undoToastKey(id))
    }

    /// 离开页面时把所有未落地的删除立即落地(不再有机会撤销)。
    private func flushPendingDeletes() {
        for id in Array(pendingDeleteTasks.keys) {
            pendingDeleteTasks[id]?.cancel()
            pendingDeleteTasks[id] = nil
            if let source = sourceStore.source(id: id) { deleteSource(source) }
        }
        optimisticallyHiddenIDs.removeAll()
        undoToasts.dismissAll()
    }

    private func deleteSource(_ source: MusicSource) {
        // Cancel any active scan first — otherwise it keeps adding songs back.
        // The global source-lifecycle coordinator batches library/cache removal
        // across rapid deletions; doing it here as well caused duplicate
        // full-library rebuilds and per-song cache invalidations.
        stopBackgroundWork(for: source.id)
        // Soft-delete: the row moves to "Recently Deleted" and stays
        // recoverable for the retention window. Credentials, OAuth tokens,
        // app credentials and cloud directory names are deliberately NOT
        // wiped here — destroying them on soft-delete would leave a restored
        // source unable to log in / re-authorize. Their physical removal
        // belongs to the permanent-purge stage.
        sourceStore.remove(id: source.id)
        scanService.removeSynologyAPI(for: source.id)
    }

    private func stopBackgroundWork(for sourceID: String) {
        scanService.cancelScan(for: sourceID)
        scanService.removeCheckpoint(for: sourceID)
    }

    /// 停用源时暂停它名下的后台工作: 扫描, 以及 SourceManager 里的整源
    /// 离线批量 / 单曲离线下载 / 后台缓存 / MV 下载。
    private func pauseBackgroundWork(for sourceID: String) {
        scanService.cancelScan(for: sourceID)
        sourceManager.sourceAvailabilityDidChange(sourceID: sourceID, isEnabled: false)
    }

    private func isManagedLocalImportSource(_ source: MusicSource) -> Bool {
        #if os(iOS)
        return LocalImportService.isManagedSource(source)
        #else
        return false
        #endif
    }

    private func currentSource(for source: MusicSource) -> MusicSource {
        sourceStore.source(id: source.id) ?? source
    }

    private func updateSource(_ sourceID: String, mutate: (inout MusicSource) -> Void) {
        sourceStore.update(sourceID, mutate: mutate)
    }

    private func directoryDisplayName(for path: String, source: MusicSource) -> String {
        if SourceDirectorySelectionPolicy.selectableRootPath(
            for: source.type,
            browserPath: path
        ) != nil {
            return source.basePath ?? String(localized: "shared_folders")
        }

        if source.type.isCloudDrive {
            if let displayName = source.scannedDirectoryDisplayNames[path],
               !displayName.isEmpty {
                return displayName
            }
            if let displayName = CloudDirectoryNameStore.displayName(for: path, sourceID: source.id),
               !displayName.isEmpty {
                return displayName
            }
            if let displayName = scanService.libraryFolderSyncIndex(for: source.id)
                .values.first(where: { $0.path == path })?.displayName,
               !displayName.isEmpty {
                return displayName
            }
        }

        if path == "/" {
            if source.type == .local {
                return source.name
            }
            return String(localized: "shared_folders")
        }

        if let readable = SourceDirectoryLabelPolicy.readableFallback(
            path: path,
            sourceType: source.type
        ) {
            return readable
        }
        return "\(source.type.displayName) · \(String(localized: "current_directory"))"
    }

}

#if DEBUG
/// 调试启动钩子只点进去一次,返回来源页时不再自动打开。
@MainActor
enum SourcesDebugLaunch {
    static var didOpenSource = false
}
#endif

struct SourceDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SourceManager.self) private var sourceManager

    let source: MusicSource
    @State private var report: SourceDiagnosticReport?
    @State private var isRunning = false
    @State private var progress = SourceDiagnosticProgress()
    @State private var runID = UUID()

    @ViewBuilder
    var body: some View {
        #if os(macOS)
        // 和其他 Mac 弹框同一套: 标题行写源名, 「再检查一次」「完成」放底栏(原来是标题行里两颗系统小按钮)。
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("source_diagnostics"),
                subtitle: Text(verbatim: source.name),
                systemImage: "stethoscope"
            )
            diagnosticsList
            MacSheetFooter {
                Button {
                    runID = UUID()
                } label: {
                    Label("source_diag_run_again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.macSheet)
                .disabled(isRunning)
                .accessibilityIdentifier("sourceDiagnosticsRunAgain")
            } trailing: {
                Button("done") { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("sourceDiagnosticsDone")
            }
        }
        .tint(PMColor.brand)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 460, idealHeight: 540)
        #else
        NavigationStack {
            diagnosticsList
            .navigationTitle("source_diagnostics")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        runID = UUID()
                    } label: {
                        Label("source_diag_run_again", systemImage: "arrow.clockwise")
                    }
                    .disabled(isRunning)
                }
            }
        }
        #endif
    }

    private var diagnosticsList: some View {
        List {
            if isRunning {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: String(localized: "source_diag_progress_format"),
                                    progress.completedChecks, progress.totalChecks))
                        ProgressView(value: Double(progress.completedChecks), total: Double(max(1, progress.totalChecks)))
                    }
                    .padding(.vertical, 4)
                }
            }

            if !progress.checks.isEmpty {
                Section("source_diag_checks") {
                    ForEach(progress.checks) { check in
                        diagnosticRow(check)
                    }
                }
            }
            if let report, !isRunning {
                Section {
                    summaryRow(report)
                }
            }
        }
        .task(id: runID) {
            await runDiagnostics()
        }
        .refreshable {
            guard !isRunning else { return }
            runID = UUID()
        }
    }

    private func summaryRow(_ report: SourceDiagnosticReport) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: iconName(for: report.summaryStatus))
                .font(.title3)
                .foregroundStyle(tint(for: report.summaryStatus))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(report.wasCancelled ? String(localized: "source_diag_cancelled") : summaryTitle(for: report.summaryStatus))
                    .font(.headline)
                if !report.connections.isEmpty {
                    Text(String(format: String(localized: "source_diag_routes_format"),
                                report.connections.filter(\.isAvailable).count, report.connections.count))
                        .font(.subheadline)
                }
                Text(String(format: String(localized: "source_diag_check_counts_format"),
                            report.checks.filter { $0.status == .passed }.count,
                            report.checks.filter { $0.status == .warning }.count,
                            report.checks.filter { $0.status == .failed }.count,
                            report.checks.filter { $0.status == .skipped }.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(format: String(localized: "source_diag_summary_detail_format"), report.sourceName, elapsedText(report)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func diagnosticRow(_ check: SourceDiagnosticCheck) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if check.status == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: iconName(for: check.status))
                        .font(.body)
                        .foregroundStyle(tint(for: check.status))
                }
            }
            .frame(width: 24)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(check.title)
                    .font(.body)
                    .fontWeight(.medium)
                Text(check.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !check.suggestion.isEmpty {
                    Text(check.suggestion)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func runDiagnostics() async {
        guard !isRunning else { return }
        isRunning = true
        report = nil
        progress = SourceDiagnosticProgress()
        defer { isRunning = false }
        let result = await sourceManager.diagnoseAllConnections(source: source) { progress = $0 }
        guard !Task.isCancelled else { return }
        report = result
    }

    private func elapsedText(_ report: SourceDiagnosticReport) -> String {
        let elapsed = max(0.1, report.finishedAt.timeIntervalSince(report.startedAt))
        return String(format: "%.1fs", elapsed)
    }

    private func summaryTitle(for status: SourceDiagnosticStatus) -> String {
        switch status {
        case .running: String(localized: "source_diag_running")
        case .skipped: String(localized: "source_diag_skipped")
        case .passed: String(localized: "source_diag_summary_ok")
        case .warning: String(localized: "source_diag_summary_warning")
        case .failed: String(localized: "source_diag_summary_failed")
        }
    }

    private func iconName(for status: SourceDiagnosticStatus) -> String {
        switch status {
        case .running: "circle.dotted"
        case .skipped: "minus.circle"
        case .passed: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    private func tint(for status: SourceDiagnosticStatus) -> Color {
        switch status {
        case .running: .accentColor
        case .skipped: .secondary
        case .passed: .green
        case .warning: .orange
        case .failed: .red
        }
    }
}

/// 把"读扫描状态"这件事关在一小块视图里。
///
/// 扫描期间 `ScanService.scanStates` 一秒要发布好几次, 而 Observation 的粒度是
/// 整个字典 —— 来源卡片主体只要读它一下, 每一次进度更新就会把整张卡片连同长按
/// 菜单、滑动操作和整排按钮重新构造一遍, 正好跟列表滑动抢主线程, 于是"一边扫描
/// 一边滑音乐源页"必然掉帧。真正跟着进度动的只有几小块, 让它们各自订阅, 卡片
/// 主体就不必跟着重算了。
/// 整源缓存这一轮的计数(#313)。计数在 SourceManager 里,页面重建后也接得上;原来存在页面状态里,
/// 一丢就改成拿「此刻还没下的」当分母、只算正在下的零头,下到九成的进度条还贴着开头。
/// 正在下的那几首的零头不进观察,跑着时每秒自己读一次。
private struct SourceCacheTallyReader<Content: View>: View {
    let sourceID: String
    @ViewBuilder let content: (OfflineSourceCacheTally?, Int64) -> Content

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        if let tally = sourceManager.offlineSourceCacheTallies[sourceID] {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                content(tally, sourceManager.offlineSourceCacheInFlightBytes(sourceID: sourceID))
            }
        } else {
            content(nil, 0)
        }
    }
}

struct SourceScanStateReader<Content: View>: View {
    let sourceID: String
    @ViewBuilder let content: (ScanService.ScanState?) -> Content

    @Environment(ScanService.self) private var scanService

    var body: some View {
        content(scanService.scanStates[sourceID])
    }
}

/// 卡片上的歌曲数:扫描中显示已扫到的首数, 扫完回到来源自己记的那个总数。
/// 只有这一小块订阅扫描进度, 卡片其余部分不跟着每帧重建。
private struct SourceSongCountMetric: View {
    let sourceID: String
    let settledCount: Int

    @Environment(ScanService.self) private var scanService

    var body: some View {
        let scanning = scanService.scanStates[sourceID]
        let count = if let scanning, scanning.isScanning || scanning.canResume {
            scanning.scannedCount
        } else {
            settledCount
        }
        SourceMetricTile(value: count.formatted(), label: String(localized: "tab_songs"), alignment: .center)
    }
}

/// 整页汇总(几个源在扫、哪些要处理)要看所有源的扫描状态, 但这份订阅不该留在
/// 页面主体上 —— 留在那里, 每一帧进度都会把整张来源列表重建一遍。把它关进这
/// 一小块里, 外面就只管布局。
struct ScanStateScope<Content: View>: View {
    @ViewBuilder let content: () -> Content

    @Environment(ScanService.self) private var scanService

    var body: some View {
        let _ = scanService.scanStates
        content()
    }
}

/// 音乐源卡片名字旁的两个小标记:这台设备上禁用了它、这台设备关了它的 iCloud 同步。
/// 两件事都只关于这台设备,标出来免得以为是在所有设备上停用或删除。
private struct SourceDeviceStateMarks: View {
    let source: MusicSource

    var body: some View {
        if !source.isEnabled {
            Text("source_disabled_on_this_device")
                .font(.caption2).fontWeight(.medium)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.red.opacity(0.12))
                .foregroundStyle(.red)
                .clipShape(Capsule())
                .fixedSize()
        }
        if MusicSourceCloudSyncPolicy.isEligible(source),
           !AppServices.shared.sourcesStore.syncsViaICloud(source.id) {
            Image(systemName: "icloud.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("source_not_syncing_via_icloud"))
                .help(Text("source_not_syncing_via_icloud"))
        }
    }
}

// MARK: - 卡片零件

/// 卡片点进去的那一页,连同进去时要不要直接勾选扫描目录。
private struct SourceDetailRoute: Hashable, Identifiable {
    let source: MusicSource
    var startsScopeEditing = false

    var id: String { source.id }
}

/// 卡片底部胶囊的三种分量:中性、强调色、绿色(扫描、同步)。
enum SourceActionProminence {
    case neutral
    case accent
    case success

    var foreground: Color {
        switch self {
        case .neutral: .secondary
        case .accent: .accentColor
        case .success: .green
        }
    }

    var background: Color {
        switch self {
        case .neutral: Color(.tertiarySystemFill)
        case .accent: Color.accentColor.opacity(0.14)
        case .success: Color.green.opacity(0.16)
        }
    }

    var stroke: Color {
        switch self {
        case .neutral: Color.white.opacity(0.04)
        case .accent: Color.accentColor.opacity(0.20)
        case .success: Color.green.opacity(0.24)
        }
    }
}

/// 底部那颗胶囊的样子:按内容收窄,不撑满一行。扫描按钮和自动刷新共用。
struct SourceCardCapsuleLabel: View {
    let title: Text
    let systemImage: String
    let prominence: SourceActionProminence
    var isLoading = false

    var body: some View {
        HStack(spacing: 5) {
            if isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(prominence.foreground)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
            }
            title
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 32)
        .foregroundStyle(prominence.foreground)
        .background(Capsule().fill(prominence.background))
        .overlay(Capsule().strokeBorder(prominence.stroke, lineWidth: 0.8))
        .contentShape(Capsule())
        .fixedSize()
    }
}

/// 卡片上的「自动刷新」:关着是灰的,开着带上间隔、换成强调色。点开选间隔或关掉。
private struct SourceAutoRefreshCapsule: View {
    let source: MusicSource
    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let refresh = AppServices.shared.serverCatalogAutoRefresh
        let isOn = refresh.isEnabled(for: source.id)
        let isOffline = sourceManager.isSourceManuallyOffline(source)
        let interval = Duration.seconds(refresh.refreshInterval(for: source.id).timeInterval)
            .formatted(.units(allowed: [.hours], width: .abbreviated))
        let title = isOn
            ? "\(String(localized: "server_auto_refresh")) \(interval)"
            : String(localized: "server_auto_refresh")
        Menu {
            SourceAutoRefreshPicker(sourceID: source.id)
                .pickerStyle(.inline)
        } label: {
            SourceCardCapsuleLabel(
                title: Text(verbatim: title),
                systemImage: "clock.arrow.circlepath",
                prominence: isOn && !isOffline ? .accent : .neutral
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(!source.isEnabled || isOffline)
        .opacity(source.isEnabled && !isOffline ? 1 : 0.55)
        .accessibilityLabel(Text("server_auto_refresh"))
        .accessibilityValue(Text(verbatim: isOn ? interval : String(localized: "source_card_metric_off")))
    }
}

/// 数字条里两格之间的细竖线。
private struct SourceMetricSeparator: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 0.5, height: 26)
            .accessibilityHidden(true)
    }
}

/// 卡片头:图标、名字、精简地址与线路、右侧单源离线开关与进入箭头。
private struct SourceCardHeader: View {
    let source: MusicSource
    let openHint: LocalizedStringKey
    let showsAccount: Bool

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let supportsOffline = OfflineModeState.supportsOfflineMode(for: source.type)
        let isOffline = supportsOffline && sourceManager.isSourceManuallyOffline(source)
        let isGlobalOffline = sourceManager.isGlobalOfflineMode
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: source.type.iconName)
                .font(.title3.weight(.medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(
                    source.isEnabled
                        ? (isOffline ? Color.orange.gradient : source.type.brandTint.gradient)
                        : Color.gray.gradient,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(source.name)
                        .font(.headline)
                        .lineLimit(1)
                    SourceDeviceStateMarks(source: source)
                }
                SourceCardConnectionLine(source: source, showsAccount: showsAccount)
                if source.type.isAwaitingPublicAPI {
                    Label(source.type.subtitle, systemImage: "clock.badge.exclamationmark")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 6)
            if supportsOffline {
                Button {
                    if !isGlobalOffline {
                        sourceManager.setSourceManuallyOffline(!isOffline, sourceID: source.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "wifi.slash")
                            .font(.system(size: 11, weight: .semibold))
                        if isOffline {
                            Text("offline_mode_short")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, isOffline ? 8 : 7)
                    .padding(.vertical, 5)
                    .foregroundStyle(isOffline ? .orange : .secondary)
                    .background(
                        isOffline ? Color.orange.opacity(0.16) : Color.primary.opacity(0.06),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(isGlobalOffline)
                .opacity(isGlobalOffline ? 0.85 : 1)
                .accessibilityLabel(Text(LocalizedStringKey(isOffline ? "offline_mode_disable_source" : "offline_mode_enable_source")))
                .accessibilityIdentifier("sources.card.offline.\(source.id)")
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityLabel(Text(openHint))
        }
    }
}

/// 类型、线路与精简主机地址。切线路时地址同步跟着切，方便直观确认当前连的是哪台主机。
private struct SourceCardConnectionLine: View {
    let source: MusicSource
    let showsAccount: Bool

    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        let activeRoute = route
        let address = SourceCardPresentationPolicy.compactAddress(for: source, displayedRoute: activeRoute)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(verbatim: typeAndAccountLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let activeRoute {
                    SourceRouteChip(source: source, route: activeRoute)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let address {
                Text(verbatim: address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var typeAndAccountLabel: String {
        if let account {
            return "\(source.type.displayName) · \(account)"
        }
        return source.type.displayName
    }

    private var route: SourceConnectionCandidate? {
        guard let configuration = source.connectionConfiguration else { return nil }
        return SourceCardPresentationPolicy.displayedRoute(
            candidates: source.connectionCandidates,
            active: sourceManager.activeConnectionRoutes[source.id],
            lastSuccessful: sourceManager.lastSuccessfulConnectionRoutes[source.id],
            selected: configuration.effectiveSelectedRoute
        )
    }

    private var account: String? {
        guard showsAccount,
              let name = source.username?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        return name
    }
}

