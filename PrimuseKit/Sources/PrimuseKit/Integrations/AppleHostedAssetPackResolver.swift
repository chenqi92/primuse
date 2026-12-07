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
    public static func ensureLocalAvailability(
        ofAssetPackWithID id: String,
        manager: AssetPackManager,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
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
        try await AssetPackDownloadWatch.run(events: events, progress: progress) {
            let pack = try await AppleHostedAssetPackResolver.assetPack(withID: id, manager: manager)
            try await manager.ensureLocalAvailability(of: pack, requireLatestVersion: false)
        }
    }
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
