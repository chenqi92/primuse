#if os(macOS)
import SwiftUI
import PrimuseKit

struct MacSourceCacheRequest: Identifiable {
    let id = UUID()
    let source: MusicSource
    let songs: SourceCacheSongs
    let estimate: SourceManager.OfflineSourceCacheEstimate
}

struct MacSourceCacheRun: Identifiable {
    let id = UUID()
    let sourceID: String
    let sourceName: String
    let songs: SourceCacheSongs
    let estimate: SourceManager.OfflineSourceCacheEstimate
}

struct MacSourceCacheCompletion: Identifiable {
    let id = UUID()
    let sourceName: String
    let result: OfflineDownloadBatchResult
}

enum MacSourceCacheAlert: Identifiable {
    case confirm(MacSourceCacheRequest), completed(MacSourceCacheCompletion), stopCaching(MusicSource)
    case localImportOutcome(LocalSourceImportSupport.ImportAlert)
    var id: String {
        switch self {
        case .confirm(let r): "confirm-\(r.id.uuidString)"
        case .completed(let c): "completed-\(c.id.uuidString)"
        case .stopCaching(let s): "stop-\(s.id)"
        case .localImportOutcome(let a): "import-\(a.id.uuidString)"
        }
    }
}

struct MacSourceCacheProgressState: Equatable {
    let completedCount: Int, failedCount: Int, totalCount: Int
    let downloadedKnownBytes: Int64, remainingKnownBytes: Int64, unknownCount: Int
    let fraction: Double?

    init(tally: OfflineSourceCacheTally, inFlightBytes: Int64) {
        completedCount = tally.completedCount
        failedCount = tally.failedCount
        totalCount = tally.totalCount
        downloadedKnownBytes = tally.downloadedBytes(inFlightBytes: inFlightBytes)
        remainingKnownBytes = tally.remainingBytes(inFlightBytes: inFlightBytes)
        unknownCount = tally.unknownCount
        fraction = tally.fraction(inFlightBytes: inFlightBytes)
    }

    init(estimate: SourceManager.OfflineSourceCacheEstimate) {
        let handledCount = estimate.alreadyCachedCount + estimate.failedCount
        completedCount = estimate.alreadyCachedCount
        failedCount = estimate.failedCount
        totalCount = estimate.totalCount
        downloadedKnownBytes = 0
        remainingKnownBytes = max(0, estimate.knownBytes)
        unknownCount = estimate.unknownCount
        if estimate.knownBytes > 0 { fraction = 0 }
        else if estimate.totalCount > 0 { fraction = min(1, max(0, Double(handledCount) / Double(estimate.totalCount))) }
        else { fraction = nil }
    }
}

struct MacSourceCacheTallyReader<Content: View>: View {
    let sourceID: String
    @ViewBuilder let content: (OfflineSourceCacheTally?, Int64) -> Content
    @Environment(SourceManager.self) private var sourceManager

    var body: some View {
        if let tally = sourceManager.offlineSourceCacheTallies[sourceID] {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                content(tally, sourceManager.offlineSourceCacheInFlightBytes(sourceID: sourceID))
            }
        } else { content(nil, 0) }
    }
}

struct MacSourcesModalSheet<Content: View>: View {
    let title: Text
    var subtitle: Text? = nil
    var systemImage: String? = nil
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            MacSheetHeader(title, subtitle: subtitle, systemImage: systemImage, onClose: onClose)
            NavigationStack { content() }
            MacSheetFooter { Button("done", action: onClose).buttonStyle(.macSheetPrimary) }
        }
        .background(PMColor.bg)
    }
}

extension MacSourcesView {
    func macSourceCacheAlert(_ alert: MacSourceCacheAlert) -> Alert {
        switch alert {
        case .confirm(let request):
            return Alert(
                title: Text("source_cache_all_title"),
                message: Text(verbatim: Self.cacheConfirmationMessage(for: request)),
                primaryButton: .default(Text("source_cache_all_confirm")) { startCaching(request) },
                secondaryButton: .cancel()
            )
        case .completed(let completion):
            return Alert(
                title: Text(verbatim: Self.cacheCompletionTitle(for: completion)),
                message: Text(verbatim: Self.cacheCompletionMessage(for: completion)),
                dismissButton: .default(Text("done"))
            )
        case .stopCaching(let source):
            return Alert(
                title: Text(verbatim: String(format: String(localized: "source_cache_stop_title_format"), source.name)),
                message: Text("source_cache_stop_message"),
                primaryButton: .destructive(Text("source_cache_stop_action")) {
                    sourceManager.cancelSourceOfflineCache(sourceID: source.id)
                },
                secondaryButton: .cancel()
            )
        case .localImportOutcome(let alert):
            return Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("ok"))
            )
        }
    }

    func handleMacSourcesURLDrop(_ urls: [URL]) -> Bool {
        IncomingDocument.handleDroppedMacSourcesURLs(urls)
    }

    func presentBackgroundLocalImportOutcomeIfNeeded(isAddSheetOpen: Bool) {
        guard !isAddSheetOpen,
              ExistingLocalImportCoordinator.shared.hasUnannouncedOutcome,
              let outcome = ExistingLocalImportCoordinator.shared.takeUnannouncedOutcome(),
              let alert = LocalSourceImportSupport.alert(for: outcome, dismissOnSuccess: false) else { return }
        sourceCacheAlert = .localImportOutcome(alert)
    }

    @ViewBuilder
    var macBackgroundLocalImportBanner: some View {
        if let progress = ExistingLocalImportCoordinator.shared.progress {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("local_import_progress_title")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                    Text(verbatim: LocalSourceImportSupport.progressMessage(progress))
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("cancel") { ExistingLocalImportCoordinator.shared.cancel() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(PMColor.matBtn, in: .rect(cornerRadius: 6))
                    .disabled(progress.phase == .cancelling)
            }
            .padding(12)
            .pmCard(cornerRadius: PMRadius.l)
        }
    }

    func supportsWholeSourceOfflineCache(_ source: MusicSource) -> Bool {
        source.type != .appleMusic
            && source.id != AppleMusicLibraryService.systemSourceID
            && SourceCachePlayableSources.shared.hasPlayableSongs(source.id, library: library)
    }

    func macCachePresentation(for source: MusicSource) -> SourceCacheActivityPresentation {
        SourceCachePresentationPolicy.resolve(
            sourceID: source.id,
            preparingSourceID: preparingCacheSourceID,
            locallyTrackedBatchSourceID: activeCacheRun?.sourceID,
            activeBatchSourceIDs: sourceManager.activeOfflineSourceCacheSourceIDs
        )
    }

    @ViewBuilder
    func macSourceCacheMenuButton(_ source: MusicSource) -> some View {
        if supportsWholeSourceOfflineCache(source) {
            let presentation = macCachePresentation(for: source)
            let canStop = presentation.isCachingCurrentSource
                && sourceManager.activeOfflineSourceCacheSourceIDs.contains(source.id)
            if canStop {
                Button(role: .destructive) { sourceCacheAlert = .stopCaching(source) } label: {
                    Label("source_cache_stop_action", systemImage: "stop.circle")
                }
            } else {
                Button {
                    presentCacheConfirmation(for: source)
                } label: {
                    Label("source_cache_all_confirm", systemImage: "arrow.down.circle")
                }
                .disabled(presentation.isCurrentSourceBusy || presentation.isBlockedByAnotherSource || !source.isEnabled)
            }
        }
    }

    @ViewBuilder
    func macSourceCacheActionPill(_ source: MusicSource) -> some View {
        if supportsWholeSourceOfflineCache(source) {
            let presentation = macCachePresentation(for: source)
            let canStop = presentation.isCachingCurrentSource
                && sourceManager.activeOfflineSourceCacheSourceIDs.contains(source.id)
            if canStop {
                MacPillButton(title: "source_cache_stop_action", systemImage: "stop.circle", tint: PMColor.warn) {
                    sourceCacheAlert = .stopCaching(source)
                }
                .accessibilityIdentifier("sources.cache.stop.\(source.id)")
            } else {
                MacPillButton(
                    title: presentation.isCurrentSourceBusy ? "source_cache_all_loading" : "source_cache_all_short",
                    systemImage: "arrow.down.circle"
                ) {
                    presentCacheConfirmation(for: source)
                }
                .disabled(presentation.isCurrentSourceBusy || presentation.isBlockedByAnotherSource || !source.isEnabled)
                .accessibilityIdentifier("sources.cache.download.\(source.id)")
            }
        }
    }

    @ViewBuilder
    func macSourceCacheProgressSection(_ source: MusicSource) -> some View {
        MacSourceCacheTallyReader(sourceID: source.id) { tally, inFlightBytes in
            if let tally {
                macSourceCacheProgressView(MacSourceCacheProgressState(tally: tally, inFlightBytes: inFlightBytes))
            } else if let run = activeCacheRun, run.sourceID == source.id {
                macSourceCacheProgressView(MacSourceCacheProgressState(estimate: run.estimate))
            }
        }
    }

    private func macSourceCacheProgressView(_ progress: MacSourceCacheProgressState) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ProgressView(value: progress.fraction).tint(theme.uiAccentColor)
            HStack {
                Text(verbatim: Self.progressMessage(for: progress)).lineLimit(1)
                Spacer()
                Text(verbatim: "\(progress.completedCount)/\(progress.totalCount)").monospacedDigit()
            }
            .font(.system(size: 10.5))
            .foregroundStyle(PMColor.textMuted)
        }
        .padding(10)
        .background(PMColor.bgDeep.opacity(0.5), in: .rect(cornerRadius: 9))
    }

    func presentCacheConfirmation(for source: MusicSource) {
        if let trustTarget = Self.explicitHTTPTrustTarget(for: source),
           !SSLTrustStore.shared.allowsInsecureHTTP(domain: trustTarget) {
            Task { @MainActor in
                guard await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: trustTarget) else { return }
                presentCacheConfirmation(for: source)
            }
            return
        }
        let songs = SourceCacheSongs.forSource(source.id, library: library)
        cachePreparationTask?.cancel()
        preparingCacheSourceID = source.id
        cachePreparationTask = Task { @MainActor in
            let prepared = await songs.prepared(library: library, sourceManager: sourceManager)
            guard !Task.isCancelled, preparingCacheSourceID == source.id else { return }
            preparingCacheSourceID = nil
            cachePreparationTask = nil
            guard let prepared else { return }
            sourceCacheAlert = .confirm(MacSourceCacheRequest(source: source, songs: prepared.songs, estimate: prepared.estimate))
        }
    }

    func startCaching(_ request: MacSourceCacheRequest) {
        let run = MacSourceCacheRun(
            sourceID: request.source.id, sourceName: request.source.name,
            songs: request.songs, estimate: request.estimate
        )
        activeCacheRun = run
        Task { @MainActor in
            let result = await request.songs.download(
                sourceID: request.source.id, sourceName: request.source.name, sourceManager: sourceManager
            )
            guard activeCacheRun?.id == run.id else { return }
            activeCacheRun = nil
            guard !result.wasCancelled else { return }
            sourceCacheAlert = .completed(MacSourceCacheCompletion(sourceName: request.source.name, result: result))
        }
    }

    static func explicitHTTPTrustTarget(for source: MusicSource) -> String? {
        let routed = source.connectionConfiguration != nil
            ? source.connectionCandidates.map { source.applyingConnectionCandidate($0) } : [source]
        for candidate in routed {
            let usesHTTP: Bool = switch candidate.type {
            case .synology, .synologyAudioStation: candidate.effectiveSynologyConnectionMode == .address
            case .qnap, .ugreen, .fnos, .webdav, .openList, .s3, .jellyfin, .emby, .plex,
                 .subsonic, .navidrome, .airsonic, .gonic, .zspace, .daoliyu, .audiobookshelf, .tingReader: true
            case .fnMusic: candidate.effectiveFnMusicConnectionMode == .address
            default: false
            }
            guard usesHTTP,
                  let url = NetworkURLBuilder.baseURL(host: candidate.host ?? "", scheme: candidate.useSsl ? "https" : "http", port: candidate.port),
                  TrustedHTTPTransport.requiresPlainSocket(for: url),
                  let target = TrustedHTTPTransport.trustTarget(for: url),
                  !SSLTrustStore.shared.allowsInsecureHTTP(domain: target) else { continue }
            return target
        }
        return nil
    }

    static func progressMessage(for progress: MacSourceCacheProgressState) -> String {
        let network = NetworkMonitor.shared
        if network.hasDeterminedPath, !network.isReachable {
            return String(localized: "source_cache_waiting_network")
        }
        let downloaded = cacheSizeDescription(knownBytes: progress.downloadedKnownBytes, unknownCount: 0)
        let remaining = cacheSizeDescription(knownBytes: progress.remainingKnownBytes, unknownCount: progress.unknownCount)
        if progress.failedCount > 0 {
            return String(format: String(localized: "source_cache_progress_with_failed_format"), downloaded, remaining, progress.failedCount)
        }
        return String(format: String(localized: "source_cache_progress_format"), downloaded, remaining)
    }

    static func cacheConfirmationMessage(for request: MacSourceCacheRequest) -> String {
        let size = cacheSizeDescription(knownBytes: request.estimate.knownBytes, unknownCount: request.estimate.unknownCount)
        if request.estimate.alreadyCachedCount > 0 {
            return String(
                format: String(localized: "source_cache_all_message_with_cached_format"),
                request.source.name, request.estimate.totalCount, size, request.estimate.alreadyCachedCount
            )
        }
        return String(format: String(localized: "source_cache_all_message_format"), request.source.name, request.estimate.totalCount, size)
    }

    static func cacheCompletionTitle(for completion: MacSourceCacheCompletion) -> String {
        if completion.result.succeeded { return String(localized: "source_cache_success_title") }
        if completion.result.stopReason != nil { return String(localized: "source_cache_stopped_title") }
        if completion.result.completedCount == 0 { return String(localized: "source_cache_failed_title") }
        return String(localized: "source_cache_partial_title")
    }

    static func cacheCompletionMessage(for completion: MacSourceCacheCompletion) -> String {
        let size = cacheSizeDescription(knownBytes: completion.result.byteCount, unknownCount: 0)
        if completion.result.succeeded {
            return String(format: String(localized: "source_cache_success_message_format"), completion.sourceName, completion.result.completedCount, completion.result.requestedCount, size)
        }
        if let stopReason = completion.result.stopReason {
            let format = switch stopReason {
            case .insufficientStorage: String(localized: "source_cache_stopped_storage_format")
            case .networkUnavailable: String(localized: "source_cache_stopped_network_format")
            case .sourceUnreachable: String(localized: "source_cache_stopped_unreachable_format")
            case .sourceAuthentication: String(localized: "source_cache_stopped_auth_format")
            }
            return String(format: format, completion.sourceName, completion.result.completedCount, completion.result.requestedCount, size)
        }
        return String(format: String(localized: "source_cache_partial_message_format"), completion.sourceName, completion.result.completedCount, completion.result.requestedCount, completion.result.failedCount, size)
    }

    static func cacheSizeDescription(knownBytes: Int64, unknownCount: Int) -> String {
        let known = ByteCountFormatter.string(fromByteCount: knownBytes, countStyle: .file)
        if knownBytes <= 0, unknownCount > 0 { return String(format: String(localized: "source_cache_size_unknown_only_format"), unknownCount) }
        if unknownCount > 0 { return String(format: String(localized: "source_cache_size_known_plus_unknown_format"), known, unknownCount) }
        return known
    }
}
#endif
