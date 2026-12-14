import Foundation
import PrimuseKit
#if canImport(BackgroundAssets)
import BackgroundAssets
import System
#endif

extension KaraokeVocalModel {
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

    /// Checks Apple's Background Assets cloud catalog for either a newly published
    /// `KaraokeHarmonyModel` (when the device currently only holds legacy `KaraokeVocalModel`)
    /// or a newer version of the installed separation pack.
    static func checkCloudUpdate() async -> Bool {
        #if canImport(BackgroundAssets)
        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, *),
           let manager = BackgroundAssetsPrerequisites.manager {
            let harmonyInstalledVer = installedPackVersion(for: harmonyAssetPackID)
            let demucsInstalledVer = installedPackVersion(for: assetPackID)
            let status = await AppleHostedAssetPackResolver.hasCloudUpdate(
                primaryID: harmonyAssetPackID,
                fallbackID: assetPackID,
                installedPrimaryVersion: harmonyInstalledVer,
                installedFallbackVersion: demucsInstalledVer,
                manager: manager
            )
            // Seed baseline version on first check so future cloud bumps (v1 -> v2) compare accurately.
            if !Task.isCancelled, !status.hasUpdate {
                if isHarmonyAvailableLocally(), harmonyInstalledVer == 0, let v = status.currentPrimaryVersion {
                    recordInstalledPackVersion(v, for: harmonyAssetPackID)
                } else if !isHarmonyAvailableLocally(), isAvailableLocally(), demucsInstalledVer == 0, let v = status.currentFallbackVersion {
                    recordInstalledPackVersion(v, for: assetPackID)
                }
            }
            return status.hasUpdate
        }
        #endif
        return false
    }
}

extension KaraokeSeparationService {
    func removeModel() async throws {
        guard !isRemovingModel, downloadTask == nil else { throw KaraokeSeparationError.modelUnavailable }
        isRemovingModel = true
        defer { isRemovingModel = false }
        updateCheckTask?.cancel()
        updateCheckTask = nil
        isCheckingModelUpdate = false
        lastAutomaticUpdateCheckAt = nil
        hasModelUpdate = false
        cancelSeparations()
        let id = UUID()
        try await preparationGate.acquire(id)
        defer { preparationGate.release(id) }
        separator = nil
        separatorLoad = nil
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

    /// Checks Apple's Background Assets catalog for a newer separation model.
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
        let task = Task.detached(priority: .utility) {
            await KaraokeVocalModel.checkCloudUpdate()
        }
        updateCheckTask = task
        let found = await task.value
        guard updateCheckTask == task else { return false }
        updateCheckTask = nil
        isCheckingModelUpdate = false
        hasModelUpdate = found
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
        guard !isRemovingModel, downloadTask == nil, modelState == .ready else { return }
        let previousCacheVersion = KaraokeVocalModel.cacheVersion
        let hadLocalModelBefore = KaraokeVocalModel.isAvailableLocally()
        modelState = .downloading(0)
        modelFailureReason = nil
        separator = nil
        separatorLoad = nil

        downloadTask = Task { @MainActor in
            do {
                try await KaraokeVocalModel.download(forceUpdate: true) { fraction in
                    Task { @MainActor in
                        guard case .downloading = self.modelState else { return }
                        self.modelState = .downloading(fraction)
                    }
                }
                self.hasModelUpdate = false
                if KaraokeVocalModel.cacheVersion != previousCacheVersion {
                    // New model build/version changes `stemURL(for:)`, so clear in-memory ready states
                    // to let subsequent or active tracks re-separate with the updated model.
                    self.onsetCache.removeAll()
                    for (id, st) in self.songStates where st == .ready {
                        self.songStates.removeValue(forKey: id)
                    }
                }
                self.modelState = .ready
            } catch {
                let nsError = error as NSError
                let channel = Bundle.main.distributionChannel
                plog("⚠️ Karaoke: model update failed channel=\(channel.rawValue) domain=\(nsError.domain) code=\(nsError.code): \(String(describing: error))")
                self.modelFailureReason = AssetPackDownloadFailureText.reason(for: error)
                if hadLocalModelBefore && KaraokeVocalModel.isAvailableLocally() {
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
