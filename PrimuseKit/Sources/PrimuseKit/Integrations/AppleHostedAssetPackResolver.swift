#if canImport(BackgroundAssets) && !os(watchOS)
import BackgroundAssets

@available(iOS 26.4, macOS 26.4, tvOS 26.4, *)
public enum AppleHostedAssetPackResolver {
    public static func assetPack(withID id: String, manager: AssetPackManager) async throws -> AssetPack {
        try await resolve(
            withID: id,
            lookup: { try await manager.assetPack(withID: $0) },
            refresh: { _ = try await manager.checkForUpdates() }
        )
    }

    static func resolve<Pack: Sendable>(
        withID id: String,
        lookup: @Sendable (String) async throws -> Pack,
        refresh: @Sendable () async throws -> Void
    ) async throws -> Pack {
        try Task.checkCancellation()
        do {
            return try await lookup(id)
        } catch ManagedBackgroundAssetsError.assetPackNotFound(let missingID) where missingID == id {
            // A pack published after installation can be absent from the cached manifest.
            // Refresh once; repeating the cached lookup alone never discovers that pack.
            try Task.checkCancellation()
            try await refresh()
            try Task.checkCancellation()
            return try await lookup(id)
        }
    }

    /// 找到资源包并等它下到本机,进度转给 `progress`。查找和下载一起计时:系统报失败、长时间没有进展、
    /// 被取消时不再干等,见 `AssetPackDownloadWatch`。
    @discardableResult
    public static func ensureLocalAvailability(
        ofAssetPackWithID id: String,
        manager: AssetPackManager,
        requireLatestVersion: Bool = false,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        // 先订阅再开始下,开头那几条进展不会漏掉。
        let events = AsyncStream<AssetPackDownloadEvent> { continuation in
            let relay = Task {
                for await update in manager.statusUpdates(forAssetPackWithID: id) {
                    if let event = AssetPackDownloadEvent(update) { continuation.yield(event) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
        let versionBox = LockIsolatedInt(0)
        try await AssetPackDownloadWatch.run(events: events, progress: progress) {
            if requireLatestVersion {
                _ = try? await manager.checkForUpdates()
            }
            let pack = try await AppleHostedAssetPackResolver.assetPack(withID: id, manager: manager)
            versionBox.set(pack.version)
            try await manager.ensureLocalAvailability(of: pack, requireLatestVersion: requireLatestVersion)
        }
        return versionBox.get()
    }

    /// 刷新云端资源包清单并判断分离模型是否有新版本（含从旧包迁移到新包，或同 ID 资源包版本递增）。
    public static func hasCloudUpdate(
        primaryID: String,
        fallbackID: String,
        installedPrimaryVersion: Int,
        installedFallbackVersion: Int,
        manager: AssetPackManager
    ) async -> (hasUpdate: Bool, currentPrimaryVersion: Int?, currentFallbackVersion: Int?) {
        let diff = try? await manager.checkForUpdates()
        let primaryPack = try? await manager.assetPack(withID: primaryID)
        let fallbackPack = try? await manager.assetPack(withID: fallbackID)

        let hasUpdate = evaluateCloudUpdate(
            primaryID: primaryID,
            fallbackID: fallbackID,
            primaryCloudVersion: primaryPack?.version,
            fallbackCloudVersion: fallbackPack?.version,
            primaryLocallyAvailable: manager.assetPackIsAvailableLocally(withID: primaryID),
            updatingIDs: diff?.updatingIDs ?? [],
            installedPrimaryVersion: installedPrimaryVersion,
            installedFallbackVersion: installedFallbackVersion
        )
        return (hasUpdate, primaryPack?.version, fallbackPack?.version)
    }

    static func evaluateCloudUpdate(
        primaryID: String,
        fallbackID: String,
        primaryCloudVersion: Int?,
        fallbackCloudVersion: Int?,
        primaryLocallyAvailable: Bool,
        updatingIDs: Set<String>,
        installedPrimaryVersion: Int,
        installedFallbackVersion: Int
    ) -> Bool {
        if let primaryCloudVersion {
            if !primaryLocallyAvailable { return true }
            if updatingIDs.contains(primaryID) { return true }
            if installedPrimaryVersion > 0, primaryCloudVersion > installedPrimaryVersion { return true }
            return false
        }
        if let fallbackCloudVersion {
            if updatingIDs.contains(fallbackID) { return true }
            if installedFallbackVersion > 0, fallbackCloudVersion > installedFallbackVersion { return true }
        }
        return false
    }
}

private final class LockIsolatedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ initial: Int) { self.value = initial }
    func set(_ newValue: Int) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

@available(iOS 26.4, macOS 26.4, tvOS 26.4, *)
extension AssetPackDownloadEvent {
    init?(_ update: AssetPackManager.DownloadStatusUpdate) {
        switch update {
        case .began: self = .began
        case .paused: self = .paused
        case .downloading(_, let progress): self = .progress(progress.fractionCompleted)
        case .finished: self = .finished
        case .failed(_, let error): self = .failed(error)
        @unknown default: return nil
        }
    }
}
#endif
