import Foundation
import PrimuseKit
#if canImport(BackgroundAssets)
import BackgroundAssets
import System
#endif

extension KaraokeVocalModel {
    /// 没设过「保留和声」时的取值。147 起只下过和声模型的设备照旧用它：开着的伴唱不会突然没了，也不用为换模型
    /// 再下一遍；其余默认关。资源包管理器还没就绪时先按关处理、不记下来，下次再判断。
    static func resolvedDefaultKeepsHarmonies() -> Bool {
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
            let keeps = KaraokeSeparationModel.defaultKeepsHarmonies(
                demucsInstalled: manager.assetPackIsAvailableLocally(withID: KaraokeSeparationModel.demucs.assetPackID),
                harmonyInstalled: manager.assetPackIsAvailableLocally(withID: KaraokeSeparationModel.harmony.assetPackID)
            )
            UserDefaults.standard.set(keeps, forKey: keepsHarmoniesKey)
            return keeps
        }
        #endif
        return false
    }

    /// 两代分离模型可以同时留在本机，计量和移除使用同一组资源包。
    struct LocalPacks: Sendable {
        let isInstalled: @Sendable (String) -> Bool
        let size: @Sendable (String) async throws -> Int64
        let remove: @Sendable (String) async throws -> Void

        private var ids: [String] { [harmonyAssetPackID, assetPackID] }
        var hasInstalledPack: Bool { ids.contains(where: isInstalled) }

        func installedBytes() async throws -> Int64 {
            var total: Int64 = 0
            for id in ids where isInstalled(id) {
                total += try await size(id)
            }
            return total
        }

        func removeAll(forgetVersion: (String) -> Void) async throws {
            var failure: Error?
            for id in ids {
                if isInstalled(id) {
                    do { try await remove(id) }
                    catch { failure = error }
                }
                if !isInstalled(id) { forgetVersion(id) }
            }
            if hasInstalledPack { throw failure ?? KaraokeSeparationError.modelUnavailable }
        }

        func remove(packID: String, forgetVersion: (String) -> Void) async throws {
            var failure: Error?
            if isInstalled(packID) {
                do { try await remove(packID) }
                catch { failure = error }
            }
            if !isInstalled(packID) { forgetVersion(packID) }
            if isInstalled(packID) { throw failure ?? KaraokeSeparationError.modelUnavailable }
        }

        static var current: Self? {
            #if canImport(BackgroundAssets)
            if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *), let manager = BackgroundAssetsPrerequisites.manager {
                return Self(
                    isInstalled: { manager.assetPackIsAvailableLocally(withID: $0) },
                    size: { id in
                        #if compiler(>=6.4)
                        if #available(iOS 27.2, macOS 27.2, tvOS 27.2, *) {
                            return try await manager.localSize(ofAssetPackWithID: id, calculationMethod: .allocated)
                        }
                        #endif
                        let directory = id == harmonyAssetPackID ? harmonyModelDirectory : modelDirectory
                        return try allocatedSize(at: manager.url(for: FilePath(directory)))
                    },
                    remove: { try await manager.remove(assetPackWithID: $0) }
                )
            }
            #endif
            return nil
        }

        private static func allocatedSize(at directory: URL) throws -> Int64 {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
            var failure: Error?
            guard let files = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: Array(keys),
                errorHandler: { _, error in failure = error; return false }
            ) else { throw KaraokeSeparationError.modelUnavailable }
            var total: Int64 = 0
            for case let file as URL in files {
                let values = try file.resourceValues(forKeys: keys)
                if values.isRegularFile == true { total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0) }
            }
            if let failure { throw failure }
            return total
        }
    }

    /// Checks Apple's Background Assets cloud catalog for a newer version of the selected
    /// model's pack (「保留和声」 decides which). The other model not being installed is not an update.
    static func checkCloudUpdate() async -> Bool {
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *),
           let manager = BackgroundAssetsPrerequisites.manager {
            let packID = selectedModel.assetPackID
            let installedVersion = installedPackVersion(for: packID)
            let cloud = await AppleHostedAssetPackResolver.cloudStatus(ofAssetPackWithID: packID, manager: manager)
            let isInstalled = manager.assetPackIsAvailableLocally(withID: packID)
            let hasUpdate = KaraokeSeparationModel.hasCloudUpdate(
                isInstalled: isInstalled,
                installedVersion: installedVersion,
                cloudVersion: cloud.version,
                isUpdating: cloud.isUpdating
            )
            // Seed baseline version on first check so future cloud bumps (v1 -> v2) compare accurately.
            if !Task.isCancelled, !hasUpdate, isInstalled, installedVersion == 0, let version = cloud.version {
                recordInstalledPackVersion(version, for: packID)
            }
            return hasUpdate
        }
        #endif
        return false
    }

    static func removeSelected() async throws {
        try await remove(packID: selectedModel.assetPackID)
    }

    static func remove(packID: String) async throws {
        guard let packs = LocalPacks.current else { throw KaraokeSeparationError.modelUnavailable }
        try await packs.remove(packID: packID) { id in
            UserDefaults.standard.removeObject(forKey: versionDefaultsKey(for: id))
        }
    }
}

extension KaraokeSeparationService {
    /// 打开 AI 分离前写明要下多大:按「保留和声」选的模型。
    var modelDownloadBytes: Int64 {
        KaraokeSeparationModel.selected(keepsHarmonies: keepsHarmonies).approximateDownloadBytes
    }

    /// 下载、更新、删除模型时不换模型:那几件事收尾时按开始时选的模型判断。读 `modelStorageState`
    /// 而不是 `modelState`,设置页显示这个开关时不会在主线程上头一回去问资源包。
    var canChangeModelSelection: Bool {
        if case .downloading = modelStorageState { return false }
        return !isRemovingModel && downloadTask == nil
    }

    /// 「保留和声」开关:换用另一个分离模型。正在分的歌停下,内存里按旧模型记的结果清掉,之后按新模型
    /// 重新分离;另一个模型分好的人声轨留在缓存里(键里带模型),换回来还能直接用。新模型不在本机时,
    /// 原来模型就绪或下载失败过(在用 AI 分离)就接着下载,否则等打开 AI 分离时再下。
    func setKeepsHarmonies(_ keeps: Bool) {
        guard keeps != keepsHarmonies, canChangeModelSelection else { return }
        let wasInUse = modelState == .ready || modelState == .failed
        KaraokeVocalModel.keepsHarmonies = keeps
        keepsHarmonies = keeps
        cancelModelUpdateCheck()
        // 正在分的歌写的是旧模型的缓存键,停下来,下一拍按新模型重新开始。
        cancelSeparations()
        separator = nil
        if let activeLoad = separatorLoad {
            activeLoad.cancel()
            drainingSeparatorLoad = activeLoad
            separatorLoad = nil
        }
        replacesModelOnDownload = false
        modelFailureReason = nil
        plog("Karaoke: keeps harmonies \(keeps ? "on" : "off"), vocal model \(KaraokeVocalModel.selectedModel.assetPackID)")
        guard modelState != .unsupportedSystem else { return }
        if KaraokeVocalModel.isAvailableLocally() {
            modelState = .ready
            #if !os(tvOS)
            // 模型状态没变,伴唱不会自己换掉正挂着的人声轨。
            KaraokeSingAlong.shared.separationModelDidChange()
            #endif
        } else {
            modelState = .notDownloaded
            if wasInUse { downloadModel() }
        }
    }

    /// 缓存键变了(换了模型版本、头一回记下资源包版本):按旧键记的「分好了」和音节起点清掉,按新键重新判断。
    func forgetSeparatedSongs() {
        onsetCache.removeAll()
        for (id, state) in songStates where state == .ready {
            songStates.removeValue(forKey: id)
        }
    }

    private func cancelModelUpdateCheck() {
        updateCheckTask?.cancel()
        updateCheckTask = nil
        isCheckingModelUpdate = false
        lastAutomaticUpdateCheckAt = nil
        hasModelUpdate = false
    }

    /// Awaits any in-flight Core ML model load before mutating or removing the pack directory on disk.
    func drainSeparatorLoad() async {
        separator = nil
        let activeLoad = separatorLoad
        separatorLoad = nil
        let retiredLoad = drainingSeparatorLoad
        drainingSeparatorLoad = nil
        if let activeLoad {
            activeLoad.cancel()
            _ = try? await activeLoad.value
        }
        if let retiredLoad {
            retiredLoad.cancel()
            _ = try? await retiredLoad.value
        }
    }

    func startModelDownload(
        removeSelectedPack: @escaping @Sendable () async throws -> Void = { try await KaraokeVocalModel.removeSelected() },
        download: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void = { progress in
            try await KaraokeVocalModel.download(progress: progress)
        }
    ) {
        guard !isRemovingModel, modelState == .notDownloaded || modelState == .failed, downloadTask == nil else { return }
        let needsReplacement = replacesModelOnDownload
        if needsReplacement {
            cancelSeparations()
        }
        modelState = .downloading(0)
        modelFailureReason = nil
        // The service lives for the whole process, so strong captures are fine.
        downloadTask = Task { @MainActor in
            do {
                if needsReplacement {
                    let gateID = UUID()
                    try await self.preparationGate.acquire(gateID)
                    defer { self.preparationGate.release(gateID) }
                    await self.drainSeparatorLoad()
                    if self.replacesModelOnDownload {
                        try await removeSelectedPack()
                        self.replacesModelOnDownload = false
                    }
                }
                try await download { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        self.modelState = .downloading(fraction)
                    }
                }
                self.hasModelUpdate = false
                self.modelState = .ready
            } catch {
                let nsError = error as NSError
                let channel = Bundle.main.distributionChannel
                plog("⚠️ Karaoke: vocal model download failed channel=\(channel.rawValue) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                self.modelFailureReason = AssetPackDownloadFailureText.reason(for: error)
                self.modelState = .failed
            }
            self.downloadTask = nil
        }
    }

    func removeModel() async throws {
        guard !isRemovingModel, downloadTask == nil else { throw KaraokeSeparationError.modelUnavailable }
        isRemovingModel = true
        defer { isRemovingModel = false }
        cancelModelUpdateCheck()
        cancelSeparations()
        let id = UUID()
        try await preparationGate.acquire(id)
        defer { preparationGate.release(id) }
        await drainSeparatorLoad()
        do {
            try await KaraokeVocalModel.remove()
        } catch {
            if KaraokeVocalModel.isAvailableLocally() { modelState = .ready }
            throw error
        }
        replacesModelOnDownload = false
        modelFailureReason = nil
        #if os(tvOS)
        UserDefaults.standard.set(false, forKey: TVKaraokeSession.localAIKey)
        #else
        UserDefaults.standard.set(false, forKey: KaraokeSession.aiSeparationKey)
        KaraokeSingAlong.shared.setEnabled(false)
        #endif
        modelState = KaraokeVocalModel.isSystemSupported ? .notDownloaded : .unsupportedSystem
    }

    /// Checks Apple's Background Assets catalog for a newer version of the selected model.
    /// Automatic checks on stage/dock entry are debounced to once every 10 minutes;
    /// manual user checks pass `force: true` to poll immediately.
    @discardableResult
    func checkForModelUpdate(force: Bool = false) async -> Bool {
        guard !isRemovingModel, modelState == .ready, downloadTask == nil else { return hasModelUpdate }
        if !force, let last = lastAutomaticUpdateCheckAt, Date().timeIntervalSince(last) < 600 {
            return hasModelUpdate
        }
        if let existing = updateCheckTask {
            let found = await existing.value
            return !existing.isCancelled && found
        }
        isCheckingModelUpdate = true
        if !force { lastAutomaticUpdateCheckAt = Date() }
        let previousCacheVersion = KaraokeVocalModel.cacheVersion
        let task = Task.detached(priority: .utility) {
            await KaraokeVocalModel.checkCloudUpdate()
        }
        updateCheckTask = task
        let found = await task.value
        guard updateCheckTask == task else { return false }
        updateCheckTask = nil
        isCheckingModelUpdate = false
        hasModelUpdate = found
        // 头一回检查会记下本机资源包的版本,缓存键可能跟着变。
        if KaraokeVocalModel.cacheVersion != previousCacheVersion { forgetSeparatedSongs() }
        return found
    }

    /// User-initiated "Check for Model Update": polls Apple's cloud catalog immediately
    /// and starts downloading the update right away if a newer pack/version exists.
    func checkAndApplyModelUpdate() {
        guard downloadTask == nil else { return }
        Task { @MainActor in
            let found = await checkForModelUpdate(force: true)
            if found {
                updateModel()
            }
        }
    }

    /// Downloads the latest cloud separation model (`requireLatestVersion: true`) even when
    /// an older model is already `.ready` on disk, hot-swapping the separator upon completion
    /// while preserving the existing local model if the network drops mid-update.
    func updateModel() {
        startModelUpdate()
    }

    func startModelUpdate(
        cacheVersion: @escaping @MainActor () -> String = { KaraokeVocalModel.cacheVersion },
        isAvailableLocally: @escaping @MainActor () -> Bool = { KaraokeVocalModel.isAvailableLocally() },
        download: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void = { progress in
            try await KaraokeVocalModel.download(forceUpdate: true, progress: progress)
        }
    ) {
        guard !isRemovingModel, downloadTask == nil, modelState == .ready else { return }
        cancelModelUpdateCheck()
        cancelSeparations()
        let previousCacheVersion = cacheVersion()
        let hadLocalModelBefore = isAvailableLocally()
        modelState = .downloading(0)
        modelFailureReason = nil

        downloadTask = Task { @MainActor in
            do {
                let gateID = UUID()
                try await self.preparationGate.acquire(gateID)
                defer { self.preparationGate.release(gateID) }
                await self.drainSeparatorLoad()
                try await download { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        self.modelState = .downloading(fraction)
                    }
                }
                self.hasModelUpdate = false
                if cacheVersion() != previousCacheVersion {
                    // New model build/version changes `stemURL(for:)`, so clear in-memory ready states
                    // to let subsequent or active tracks re-separate with the updated model.
                    self.forgetSeparatedSongs()
                }
                self.modelState = .ready
            } catch {
                let nsError = error as NSError
                let channel = Bundle.main.distributionChannel
                plog("⚠️ Karaoke: model update failed channel=\(channel.rawValue) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                self.modelFailureReason = AssetPackDownloadFailureText.reason(for: error)
                if hadLocalModelBefore && isAvailableLocally() {
                    self.hasModelUpdate = true
                    self.modelState = .ready
                } else {
                    self.modelState = .failed
                }
            }
            self.downloadTask = nil
        }
    }
}
