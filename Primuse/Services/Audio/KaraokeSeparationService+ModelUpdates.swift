import Foundation
import PrimuseKit
#if canImport(BackgroundAssets)
import BackgroundAssets
#endif

extension KaraokeVocalModel {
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
            if !status.hasUpdate {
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
    /// Checks Apple's Background Assets catalog for a newer separation model.
    /// Automatic checks on stage/dock entry are debounced to once every 10 minutes;
    /// manual user checks pass `force: true` to poll immediately.
    @discardableResult
    func checkForModelUpdate(force: Bool = false) async -> Bool {
        guard modelState == .ready, downloadTask == nil else { return hasModelUpdate }
        if !force, let last = lastAutomaticUpdateCheckAt, Date().timeIntervalSince(last) < 600 {
            return hasModelUpdate
        }
        if let existing = updateCheckTask {
            return await existing.value
        }
        isCheckingModelUpdate = true
        if !force { lastAutomaticUpdateCheckAt = Date() }
        let task = Task.detached(priority: .utility) {
            await KaraokeVocalModel.checkCloudUpdate()
        }
        updateCheckTask = task
        let found = await task.value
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
        guard downloadTask == nil, modelState != .unsupportedSystem else { return }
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
