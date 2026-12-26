import Foundation
import PrimuseKit

extension CompanionAssetDownloadFlow {
    var isPlanning: Bool { planningTask != nil }

    var showsLimitPrompt: Bool {
        get { promptStage == .limit }
        set {
            if newValue {
                promptStage = .limit
            } else if promptStage == .limit {
                dismiss()
            }
        }
    }

    var showsCellularPrompt: Bool {
        get { promptStage == .cellular }
        set {
            if newValue {
                promptStage = .cellular
            } else if promptStage == .cellular {
                dismiss()
            }
        }
    }

    /// 先在后台数一遍本机缺哪些封面和歌词。全部可见歌曲、艺人、专辑艺人都一批一批地看(每批至多 `LibraryScale.maxMaterializedRows`,
    /// 看完即放),不是只看前 5,000;计划里只留缺封面、缺歌词的条目。读的途中出错时不当成「已经都在本机了」,什么也不提示。
    func begin(library: MusicLibrary, sourceManager: SourceManager) {
        guard !isPlanning, plan == nil, sourceManager.companionAssetProgress == nil else { return }
        self.sourceManager = sourceManager
        foundNothingToDownload = false
        cancelledPlanning = false
        planningTask = Task {
            guard let playlists = await library.playlistsOffTheMain(),
                  var pager = CatalogSongPager(library: library, scope: .visible),
                  var artistPager = CatalogArtistPager(library: library, albumArtists: false),
                  var albumArtistPager = CatalogArtistPager(library: library, albumArtists: true) else {
                MusicLibrary.reportWholeCollectionReadFailure("companion asset plan: the catalog cannot answer")
                planningTask = nil
                return
            }
            var builder = SourceManager.CompanionAssetPlanBuilder()
            // 艺人也一批一批看:每位补出封面引用后立刻交给计划,只留缺图的条目,不把全部艺人装进数组。
            for kind in 0..<2 {
                while let batch = kind == 0 ? artistPager.next() : albumArtistPager.next() {
                    var candidates = [Artist]()
                    candidates.reserveCapacity(batch.count)
                    for artist in batch {
                        guard !Task.isCancelled else { return }
                        guard let rows = await library.artworkOwnerSongs(.artist(artist.id)) else { planningTask = nil; return }
                        var candidate = artist
                        candidate.thumbnailPath = SubsonicArtistArtworkRequest.contextualReference(
                            artist: artist, song: MusicLibrary.preferredArtworkSong(among: rows)
                        )
                        candidates.append(candidate)
                    }
                    do { try builder.addArtists(candidates, store: .shared) } catch { planningTask = nil; return }
                }
            }
            guard !artistPager.failed, !albumArtistPager.failed else {
                MusicLibrary.reportWholeCollectionReadFailure("companion asset plan: the artist read failed part-way")
                planningTask = nil
                return
            }
            while let batch = pager.next() {
                guard !Task.isCancelled else { return }
                let scanned = Task.detached(priority: .userInitiated) { [builder, batch] () -> SourceManager.CompanionAssetPlanBuilder? in
                    var next = builder
                    do { try next.add(batch, store: .shared) } catch { return nil }
                    return next
                }
                let result = await withTaskCancellationHandler { await scanned.value } onCancel: { scanned.cancel() }
                guard !Task.isCancelled else { return }
                guard let result else { planningTask = nil; return }
                builder = result
            }
            // 读的途中出错:此前看过的不是全部,不能据此说「都在本机了」。
            guard !pager.failed else {
                MusicLibrary.reportWholeCollectionReadFailure("companion asset plan: the song read failed part-way")
                planningTask = nil
                return
            }
            let scan = Task.detached(priority: .userInitiated) { [builder] in
                try builder.finish(playlists: playlists, store: .shared)
            }
            let plan = await withTaskCancellationHandler {
                try? await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard !Task.isCancelled else { return }
            planningTask = nil
            guard let plan else { return }
            guard !plan.isEmpty else {
                foundNothingToDownload = true
                return
            }
            self.plan = plan
            if let suggestion = ArtworkStoreLimitPolicy.suggestedLimit(
                projectedBytes: plan.projectedCoverBytes,
                currentLimit: ArtworkStoreLimitSetting.currentBytes
            ) {
                suggestedLimit = suggestion
                promptStage = .limit
            } else {
                confirmNetworkThenStart()
            }
        }
    }

    func cancel() {
        promptTransitionTask?.cancel()
        promptTransitionTask = nil
        promptStage = .none
        plan = nil
        if let planningTask {
            planningTask.cancel()
            self.planningTask = nil
            cancelledPlanning = true
        } else {
            sourceManager?.cancelCompanionAssetDownload()
        }
    }

    /// 离开存储管理页时停掉未完成的统计和待切换的确认框，但不影响已经启动的后台下载。
    func cancelPlanningIfNeeded() {
        if let planningTask {
            planningTask.cancel()
            self.planningTask = nil
        }
        promptTransitionTask?.cancel()
        promptTransitionTask = nil
        if promptStage != .none || plan != nil {
            promptStage = .none
            plan = nil
        }
    }

    func statusText(for manager: SourceManager) -> String? {
        if isPlanning { return String(localized: "companion_assets_checking") }
        if manager.companionAssetProgress?.cancelled == true { return String(localized: "local_import_progress_cancelling") }
        if cancelledPlanning { return String(localized: "source_address_probe_cancelled") }
        return Self.statusText(progress: manager.companionAssetProgress, lastResult: manager.lastCompanionAssetResult,
                               foundNothing: foundNothingToDownload)
    }

    func raiseLimitAndContinue() {
        UserDefaults.standard.set(Int(suggestedLimit), forKey: ArtworkStoreLimitSetting.key)
        confirmNetworkThenStart()
    }

    func keepLimitAndContinue() {
        confirmNetworkThenStart()
    }

    func start() {
        promptTransitionTask?.cancel()
        promptTransitionTask = nil
        promptStage = .none
        guard let plan, let sourceManager else {
            self.plan = nil
            return
        }
        self.plan = nil
        sourceManager.startCompanionAssetDownload(plan)
    }

    func dismiss() {
        promptTransitionTask?.cancel()
        promptTransitionTask = nil
        promptStage = .none
        plan = nil
    }

    func confirmNetworkThenStart() {
        guard plan != nil else {
            dismiss()
            return
        }
        if isExpensiveNetwork() {
            if promptStage == .limit {
                // 等上限确认框完全退场后再弹蜂窝提示，避免 UIKit 丢弃第二个 alert 并把 `plan` 永久留在内存中。
                promptStage = .awaitingCellular
                promptTransitionTask?.cancel()
                let delay = promptTransitionDelay
                promptTransitionTask = Task { @MainActor [weak self] in
                    if delay > .zero {
                        do { try await Task.sleep(for: delay) }
                        catch { return }
                    }
                    guard !Task.isCancelled, let self,
                          self.promptStage == .awaitingCellular,
                          self.plan != nil else { return }
                    self.promptTransitionTask = nil
                    self.promptStage = .cellular
                }
            } else {
                promptStage = .cellular
            }
        } else {
            start()
        }
    }

    /// 空间上限一档的写法:「不限」或按二进制单位的大小,和音频缓存上限一样。
    static func limitLabel(_ bytes: Int64) -> String {
        guard bytes != ArtworkStoreLimitPolicy.unlimitedBytes else {
            return String(localized: "smart_limit_placeholder")
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: bytes)
    }

    /// 进行中的进度、上一轮的结果,或者「都已经在本机了」。没有可说的返回 nil。
    static func statusText(
        progress: SourceManager.CompanionAssetProgress?,
        lastResult: SourceManager.CompanionAssetProgress?,
        foundNothing: Bool
    ) -> String? {
        if let progress {
            return String(
                format: String(localized: "companion_assets_download_progress_format"),
                progress.completed,
                progress.total
            )
        }
        if foundNothing { return String(localized: "companion_assets_download_nothing") }
        guard let lastResult else { return nil }
        let result = String(
            format: String(localized: "companion_assets_download_result_format"),
            lastResult.coversSaved,
            lastResult.lyricsSaved
        )
        if lastResult.cancelled {
            return result + " " + String(localized: "source_address_probe_cancelled")
        }
        if lastResult.failed > 0 {
            return result + " " + String(format: String(localized: "companion_assets_download_failed_format"), lastResult.failed)
        }
        return result
    }
}
