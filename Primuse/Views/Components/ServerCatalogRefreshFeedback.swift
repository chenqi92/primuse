import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension ServerCatalogAutoRefreshCoordinator {
    func enabledBinding(for sourceID: String) -> Binding<Bool> {
        Binding(snapshot: isEnabled(for: sourceID)) { self.setEnabled($0, for: sourceID) }
    }

    func intervalBinding(for sourceID: String) -> Binding<SourceAutomaticRefreshInterval> {
        Binding(snapshot: refreshInterval(for: sourceID)) { self.setRefreshInterval($0, for: sourceID) }
    }

    func scanOnLaunchBinding(for sourceID: String) -> Binding<Bool> {
        Binding(snapshot: isServerScanOnLaunchEnabled(for: sourceID)) {
            self.setServerScanOnLaunchEnabled($0, for: sourceID)
        }
    }

    func removalModeBinding(for sourceID: String) -> Binding<ServerCatalogRemovalMode> {
        Binding(snapshot: catalogRemovalMode(for: sourceID)) { self.setCatalogRemovalMode($0, for: sourceID) }
    }

    /// 手动下拉刷新面向所有已启用且支持增量检查的音乐源生效，即使定时自动刷新设为关闭。
    var hasManuallyCheckableSources: Bool {
        _ = hasCheckableSources
        let services = AppServices.shared
        return services.sourcesStore.sources.contains { source in
            SourceAutomaticRefreshPolicy.supportsManualRefresh(
                for: source.type,
                isEnabled: source.isEnabled,
                isDeleted: source.isDeleted,
                isManuallyOffline: services.sourceManager.isSourceManuallyOffline(source),
                lastScannedAt: source.lastScannedAt
            )
        }
    }
}

struct TingReaderProgressSyncControls: View {
    let source: MusicSource

    var body: some View {
        let sync = AppServices.shared.tingReaderProgressSync
        VStack(alignment: .leading, spacing: 9) {
            Toggle(PMString("ting_reader_progress_auto_sync"), isOn: Binding(
                snapshot: sync.isEnabled(for: source.id),
                set: { enabled in
                    sync.setEnabled(enabled, for: source.id)
                    if enabled { Task { await sync.refresh(sourceID: source.id) } }
                }
            ))
            .toggleStyle(.switch)
            HStack {
                Button(PMString("ting_reader_progress_sync_now")) {
                    Task { await sync.refresh(sourceID: source.id, manual: true) }
                }
                .disabled(sync.refreshingSourceIDs.contains(source.id))
                if sync.refreshingSourceIDs.contains(source.id) {
                    ProgressView().controlSize(.small)
                }
            }
            if sync.failedSourceIDs.contains(source.id) {
                Text(verbatim: PMString("ting_reader_progress_sync_failed"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .padding(10)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .disabled(!source.isEnabled)
    }
}

extension View {
    /// The one-line result of a refresh the person asked for — what the check
    /// found, then what the refresh it started brought in. Mounted once at the
    /// app root so it outlives the page that asked.
    func serverCatalogRefreshFeedback() -> some View {
        modifier(ServerCatalogRefreshFeedbackModifier())
    }

    /// Pull to refresh that asks every server source whether its catalogue
    /// changed, and refreshes the ones that did. `alsoRefresh` runs first for
    /// pages that already had a pull of their own. The gesture is only offered
    /// while some source can be checked; the source list is loaded before the
    /// first frame, so this does not flip during launch.
    ///
    /// Changing `isEnabled` while the page is open rebuilds the page and loses its scroll
    /// position. For a mode the person enters and leaves, use `shouldRefresh`.
    func serverCatalogPullToRefresh(
        isEnabled: Bool = true,
        shouldRefresh: (@MainActor () -> Bool)? = nil,
        alsoRefresh: (@MainActor () async -> Void)? = nil
    ) -> some View {
        modifier(ServerCatalogPullToRefreshModifier(
            isEnabled: isEnabled,
            alsoRefresh: alsoRefresh,
            shouldRefresh: shouldRefresh
        ))
    }

    /// 歌曲页与文件夹页的下拉刷新。多选时手势还在、只是不刷新：在多选时把它拆掉会重建整张列表，滚动位置回到第一首。
    func songListPullToRefresh(selection: SongSelectionModel) -> some View {
        serverCatalogPullToRefresh(shouldRefresh: { !selection.isActive })
    }

    func homePullToOverview(
        state: HomePullToOverviewState,
        isEnabled: Bool,
        onReturn: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(HomePullToOverviewModifier(state: state, isEnabled: isEnabled, onReturn: onReturn))
    }
}

extension EnvironmentValues {
    /// 测试与取证页固定「有没有能手动检查的音乐源」；nil 时看 App 里实际的音乐源。
    @Entry var manualCatalogCheckAvailable: Bool? = nil
}

private struct ServerCatalogPullToRefreshModifier: ViewModifier {
    let isEnabled: Bool
    let alsoRefresh: (@MainActor () async -> Void)?
    let shouldRefresh: (@MainActor () -> Bool)?
    @Environment(\.manualCatalogCheckAvailable) private var checkAvailable

    func body(content: Content) -> some View {
        let coordinator = AppServices.shared.serverCatalogAutoRefresh
        let progressSync = AppServices.shared.tingReaderProgressSync
        if isEnabled, checkAvailable ?? (coordinator.hasManuallyCheckableSources || progressSync.hasSources) {
            content.refreshable {
                guard await shouldRefresh?() ?? true else { return }
                await alsoRefresh?()
                async let listening: Void = progressSync.refresh(manual: true)
                await ManualCatalogRefreshController.shared.refreshNow()
                await listening
            }
        } else if let alsoRefresh {
            content.refreshable {
                guard await shouldRefresh?() ?? true else { return }
                await alsoRefresh()
            }
        } else {
            content
        }
    }
}

@Observable @MainActor
private final class ManualCatalogRefreshController {
    fileprivate(set) var feedback: ServerCatalogAutoRefreshCoordinator.Feedback?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightSourceIDs: Set<String> = []
    @ObservationIgnored private var markers: [String: Marker] = [:]

    init() {}
}

extension ManualCatalogRefreshController {
    static let shared = ManualCatalogRefreshController()

    private struct Marker {
        let fingerprint: String
        let serverScanAt: Date?
        let itemCount: Int64?
        let contentRevision: String?
        let changeWindowStart: Date?
    }

    @MainActor
    private final class Collector {
        private let expected: Int
        private var outcomes: [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome] = [:]
        private var continuation: CheckedContinuation<[String: ServerCatalogAutoRefreshCoordinator.CheckOutcome], Never>?
        private var finished = false

        init(expected: Int) { self.expected = expected }

        func record(_ outcome: ServerCatalogAutoRefreshCoordinator.CheckOutcome, for sourceID: String) {
            guard !finished else { return }
            outcomes[sourceID] = outcome
            if outcomes.count >= expected { finish() }
        }

        func finish() {
            guard !finished else { return }
            finished = true
            continuation?.resume(returning: outcomes)
            continuation = nil
        }

        func wait() async -> [String: ServerCatalogAutoRefreshCoordinator.CheckOutcome] {
            if finished || expected == 0 { return outcomes }
            return await withCheckedContinuation { continuation in
                if self.finished {
                    continuation.resume(returning: self.outcomes)
                } else {
                    self.continuation = continuation
                }
            }
        }
    }

    private func isManuallyCheckable(_ source: MusicSource) -> Bool {
        SourceAutomaticRefreshPolicy.supportsManualRefresh(
            for: source.type,
            isEnabled: source.isEnabled,
            isDeleted: source.isDeleted,
            isManuallyOffline: AppServices.shared.sourceManager.isSourceManuallyOffline(source),
            lastScannedAt: source.lastScannedAt
        )
    }

    @discardableResult
    func refreshNow() async -> ServerCatalogRefreshSummary {
        let services = AppServices.shared
        let coordinator = services.serverCatalogAutoRefresh
        let sources = services.sourcesStore.sources.filter { isManuallyCheckable($0) }
        guard !sources.isEmpty else { return ServerCatalogRefreshSummary() }

        let autoSources = sources.filter { coordinator.isEnabled(for: $0.id) }
        let manualOnlySources = sources.filter { !coordinator.isEnabled(for: $0.id) }
        if manualOnlySources.isEmpty {
            dismissTask?.cancel()
            feedback = nil
            return await coordinator.refreshNow()
        }

        async let autoSummaryTask: ServerCatalogRefreshSummary = autoSources.isEmpty
            ? ServerCatalogRefreshSummary()
            : coordinator.refreshNow()
        let manualSummary = await checkManualOnlySources(manualOnlySources)
        let autoSummary = await autoSummaryTask
        let combined = ServerCatalogRefreshSummary(
            refreshingSourceNames: autoSummary.refreshingSourceNames + manualSummary.refreshingSourceNames,
            alreadyScanningCount: autoSummary.alreadyScanningCount + manualSummary.alreadyScanningCount,
            upToDateCount: autoSummary.upToDateCount + manualSummary.upToDateCount,
            failedSourceNames: autoSummary.failedSourceNames + manualSummary.failedSourceNames,
            postponedCount: autoSummary.postponedCount + manualSummary.postponedCount,
            stillCheckingCount: autoSummary.stillCheckingCount + manualSummary.stillCheckingCount
        )
        present(Self.makeFeedback(for: combined))
        return combined
    }

    private func checkManualOnlySources(_ sources: [MusicSource]) async -> ServerCatalogRefreshSummary {
        let collector = Collector(expected: sources.count)
        for source in sources {
            Task { @MainActor [weak self] in
                let outcome = await self?.checkSingleManualSource(source) ?? .notChecked
                collector.record(outcome, for: source.id)
            }
        }
        let timeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            collector.finish()
        }
        let outcomes = await collector.wait()
        timeout.cancel()

        var summary = ServerCatalogRefreshSummary()
        for source in sources {
            switch outcomes[source.id] {
            case .refreshing?: summary.refreshingSourceNames.append(source.name)
            case .alreadyScanning?: summary.alreadyScanningCount += 1
            case .upToDate?: summary.upToDateCount += 1
            case .failed?: summary.failedSourceNames.append(source.name)
            case .postponed?, .notChecked?: summary.postponedCount += 1
            case .checking?, nil: summary.stillCheckingCount += 1
            }
        }
        return summary
    }

    private func checkSingleManualSource(
        _ capturedSource: MusicSource
    ) async -> ServerCatalogAutoRefreshCoordinator.CheckOutcome {
        let services = AppServices.shared
        guard let source = services.sourcesStore.source(id: capturedSource.id),
              isManuallyCheckable(source) else {
            return .notChecked
        }
        if services.scanService.scanStates[source.id]?.isScanning == true {
            return .alreadyScanning
        }
        guard inFlightSourceIDs.insert(source.id).inserted else {
            return .checking
        }
        defer { inFlightSourceIDs.remove(source.id) }

        let network = NetworkMonitor.shared
        let freeBytes = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? ServerCatalogRefreshWorkPolicy.minimumFreeDiskBytes
        guard ServerCatalogRefreshWorkPolicy.eligibility(
            trigger: .userRequest,
            applicationIsActive: true,
            hasDeterminedNetwork: network.hasDeterminedPath,
            isReachable: network.isReachable,
            isOnUnmeteredNetwork: network.isOnUnmeteredNetwork,
            isLowPowerModeEnabled: false,
            hasSeriousThermalPressure: false,
            availableDiskBytes: freeBytes,
            isPlaybackBusy: false,
            requiresNetwork: source.type != .local
        ) == .allowed else {
            return .postponed
        }

        if !ServerCatalogAutoRefreshPolicy.supportsStatusProbe(source.type) {
            let didStart = services.scanService.scanSource(
                source,
                mode: .automatic,
                snapshotExecutionContext: .userInitiatedForeground,
                sourceManager: services.sourceManager,
                library: services.musicLibrary,
                sourceStore: services.sourcesStore,
                scraperService: services.scraperService
            )
            if didStart { return .refreshing }
            return services.scanService.scanStates[source.id]?.isScanning == true ? .alreadyScanning : .postponed
        }

        // 和自动刷新同一口径：只换了线路或地址不算换了曲库，上一次下拉记下的基线照用。
        let fingerprint = MusicSourceSecurityRevision.credentialScopedFingerprint(for: source)
        let existing = markers[source.id].flatMap { $0.fingerprint == fingerprint ? $0 : nil }
        do {
            let status = try await services.sourceManager.serverCatalogScanStatus(
                for: source,
                changedSince: existing?.changeWindowStart
            )
            let checkedAt = Date()
            guard let currentSource = services.sourcesStore.source(id: source.id),
                  isManuallyCheckable(currentSource) else {
                return .notChecked
            }
            let lastRevision = existing?.contentRevision
                ?? services.scanService.committedCatalogRevision(for: source.id)
            let decision = ServerCatalogRefreshPolicy.decision(
                serverIsScanning: status.isScanning,
                lastAppliedServerScanAt: existing?.serverScanAt,
                lastAppliedItemCount: existing?.itemCount,
                serverLastScanAt: status.lastCompletedScanAt,
                serverItemCount: status.itemCount,
                localLastScannedAt: currentSource.lastScannedAt,
                localSongCount: currentSource.songCount,
                lastAppliedContentRevision: lastRevision,
                serverContentRevision: status.contentRevision,
                serverChangedItemCount: status.changedItemCount,
                serverItemCountMatchesLocalSongs: ServerCatalogAutoRefreshPolicy.statusItemCountMatchesLocalSongs(currentSource.type)
            )
            guard decision != .deferWhileScanning else { return .postponed }
            let nextWindowStart = ServerCatalogChangeWindowPolicy.nextWindowStart(
                serverObservedAt: status.serverObservedAt,
                deviceCheckedAt: checkedAt
            )
            guard decision == .refresh else {
                markers[source.id] = Marker(
                    fingerprint: fingerprint,
                    serverScanAt: status.lastCompletedScanAt,
                    itemCount: status.itemCount,
                    contentRevision: status.contentRevision,
                    changeWindowStart: nextWindowStart
                )
                return .upToDate
            }
            let didStart = services.scanService.scanSource(
                currentSource,
                mode: .automatic,
                snapshotExecutionContext: .userInitiatedForeground,
                sourceManager: services.sourceManager,
                library: services.musicLibrary,
                sourceStore: services.sourcesStore,
                scraperService: services.scraperService
            )
            if didStart {
                markers[source.id] = Marker(
                    fingerprint: fingerprint,
                    serverScanAt: status.lastCompletedScanAt,
                    itemCount: status.itemCount,
                    contentRevision: status.contentRevision,
                    changeWindowStart: nextWindowStart
                )
                return .refreshing
            }
            return services.scanService.scanStates[source.id]?.isScanning == true ? .alreadyScanning : .postponed
        } catch {
            if ServerCatalogAutoRefreshCoordinator.requiresReauthentication(error) {
                SourceAuthAlert.report(sourceID: source.id, message: error.localizedDescription)
            }
            return .failed
        }
    }

    private static func makeFeedback(
        for summary: ServerCatalogRefreshSummary
    ) -> ServerCatalogAutoRefreshCoordinator.Feedback? {
        func names(_ list: [String]) -> String { list.formatted(.list(type: .and)) }
        switch summary.headline {
        case .nothingToCheck:
            return nil
        case .refreshing(let sourceNames):
            return .init(
                message: String(format: String(localized: "server_refresh_found_changes_format"), names(sourceNames)),
                tone: .info
            )
        case .alreadyScanning:
            return .init(message: String(localized: "server_refresh_already_scanning"), tone: .info)
        case .partlyUnreachable(let sourceNames):
            return .init(
                message: String(format: String(localized: "server_refresh_partly_unreachable_format"), names(sourceNames)),
                tone: .warning
            )
        case .upToDate:
            return .init(message: String(localized: "server_refresh_up_to_date"), tone: .success)
        case .unreachable(let sourceNames):
            return .init(
                message: String(format: String(localized: "server_refresh_unreachable_format"), names(sourceNames)),
                tone: .warning
            )
        case .stillChecking:
            return .init(message: String(localized: "server_refresh_still_checking"), tone: .info)
        case .postponed:
            return .init(message: String(localized: "server_refresh_postponed"), tone: .info)
        }
    }

    private func present(_ newFeedback: ServerCatalogAutoRefreshCoordinator.Feedback?) {
        guard let newFeedback else { return }
        feedback = newFeedback
        dismissTask?.cancel()
        let id = newFeedback.id
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, let self, self.feedback?.id == id else { return }
            self.feedback = nil
        }
    }
}

@Observable @MainActor
final class HomePullToOverviewState {
    private(set) var holdStartedAt: Date?
    @ObservationIgnored private var policy = HomeOverviewPullPolicy()
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var pullDistance: Double = 0
    @ObservationIgnored private var isInteracting = false

    func shouldRefresh() -> Bool { !policy.suppressesRefresh }

    fileprivate func update(
        distance: Double? = nil,
        interacting: Bool? = nil,
        enabled: Bool,
        onReturn: @escaping @MainActor () -> Void
    ) {
        if let distance { pullDistance = distance }
        if let interacting { isInteracting = interacting }
        let triggered = policy.update(
            pullDistance: pullDistance,
            isInteracting: isInteracting,
            isEnabled: enabled,
            now: ProcessInfo.processInfo.systemUptime
        )
        if triggered {
            holdTask?.cancel()
            holdTask = nil
            holdStartedAt = nil
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
            onReturn()
        } else if policy.holdStartedAt == nil {
            holdTask?.cancel()
            holdTask = nil
            holdStartedAt = nil
        } else if holdTask == nil {
            holdStartedAt = Date()
            holdTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(HomeOverviewPullPolicy.holdDuration)) }
                catch { return }
                guard let self else { return }
                self.update(enabled: enabled, onReturn: onReturn)
            }
        }
    }

    fileprivate func cancel() {
        holdTask?.cancel()
        holdTask = nil
        holdStartedAt = nil
        pullDistance = 0
        isInteracting = false
        policy.update(pullDistance: 0, isInteracting: false, isEnabled: false,
                      now: ProcessInfo.processInfo.systemUptime)
    }
}

extension HomePullToOverviewState {
    // 进度由计时器驱动，只在越过阈值或退回时通知手势状态机。
    nonisolated static func observedDistance(_ distance: Double, enabled: Bool) -> Double {
        let threshold = HomeOverviewPullPolicy.activationDistance
        return enabled && distance.isFinite && distance >= threshold ? threshold : 0
    }
}

private struct HomePullToOverviewModifier: ViewModifier {
    let state: HomePullToOverviewState
    let isEnabled: Bool
    let onReturn: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Double.self) { geometry in
                HomePullToOverviewState.observedDistance(
                    Double(-geometry.contentOffset.y - geometry.contentInsets.top), enabled: isEnabled
                )
            } action: { _, distance in
                state.update(distance: distance, enabled: isEnabled, onReturn: onReturn)
            }
            .onScrollPhaseChange { _, phase in
                state.update(interacting: phase == .interacting, enabled: isEnabled, onReturn: onReturn)
            }
            .overlay(alignment: .top) {
                if let startedAt = state.holdStartedAt {
                    HomeOverviewPullProgress(startedAt: startedAt)
                        .padding(.top, 10)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { state.cancel() }
            }
            .onDisappear { state.cancel() }
    }
}

private struct HomeOverviewPullProgress: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let progress = min(max(timeline.date.timeIntervalSince(startedAt) / HomeOverviewPullPolicy.holdDuration, 0), 1)
            ZStack {
                Circle().stroke(.secondary.opacity(0.22), lineWidth: 2.5)
                Circle().trim(from: 0, to: progress)
                    .stroke(.primary, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 24, height: 24)
            .padding(9)
            .background(.regularMaterial, in: Circle())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("home_title"))
        .accessibilityIdentifier("home.returnOverview.progress")
    }
}

private struct ServerCatalogRefreshFeedbackModifier: ViewModifier {
    func body(content: Content) -> some View {
        let feedback = ManualCatalogRefreshController.shared.feedback
            ?? AppServices.shared.serverCatalogAutoRefresh.feedback
        content
            .overlay(alignment: .top) {
                if let feedback {
                    HStack(spacing: 8) {
                        Image(systemName: Self.symbol(for: feedback.tone))
                            .foregroundStyle(Self.tint(for: feedback.tone))
                        Text(verbatim: feedback.message)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: .capsule)
                    .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .id(feedback.id)
                    .pmSlideTransition(edge: .top)
                    .allowsHitTesting(false)
                }
            }
            .pmAnimation(.list, value: feedback)
            .onChange(of: feedback?.id) { _, _ in
                guard let feedback else { return }
                Self.announce(feedback.message)
            }
    }

    private static func symbol(
        for tone: ServerCatalogAutoRefreshCoordinator.Feedback.Tone
    ) -> String {
        switch tone {
        case .success: "checkmark.circle.fill"
        case .info: "arrow.triangle.2.circlepath"
        case .warning: "exclamationmark.triangle.fill"
        }
    }

    private static func tint(
        for tone: ServerCatalogAutoRefreshCoordinator.Feedback.Tone
    ) -> Color {
        switch tone {
        case .success: .green
        case .info: .accentColor
        case .warning: .orange
        }
    }

    private static func announce(_ message: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: message)
        #elseif os(macOS)
        guard let application = NSApp else { return }
        NSAccessibility.post(
            element: application,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
        #endif
    }
}
