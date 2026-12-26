import Foundation
import PrimuseKit

#if os(iOS) || os(macOS)
// MARK: - Album categories

/// 手动给专辑分的类(专辑 / 单曲·EP / 现场)在 iPhone、iPad、Mac 之间同步,不用在每台设备上
/// 再分一遍。本机的分类由 `AlbumReleaseCategoryStore` 存着;这个键在本机 UserDefaults 里只是
/// 最近一次见到或推出的云端那份。云端那份变了就合进来(逐项取较晚的),本机有云端没有的再推上去。
/// 跟着「设置」这一路 iCloud 同步开关走。
@MainActor
final class ReleaseCategoryCloudSync {
    static let shared = ReleaseCategoryCloudSync()

    private let store = AlbumReleaseCategoryStore.shared
    private let cloud = CloudKVSSync.shared
    private let defaults = UserDefaults.standard
    private var pushTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var isStarted = false
    /// 第一次读到云端之前不推,免得把一份旧的镜像当成云端那份。
    private var isAwaitingCloudRead = true

    func start() {
        guard !isStarted else { return }
        isStarted = true
        store.onLocalChange = { [weak self] in self?.schedulePush() }
        cloud.registerMerging(key: CloudKVSKey.releaseCategories) { [weak self] in
            self?.settle()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.cloud.synchronizePendingChanges()
            self.isAwaitingCloudRead = false
            self.settle()
        }
    }

    private func schedulePush() {
        pushTask?.cancel()
        pushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    /// 云端那份有几千项时解码要几百毫秒(启动时真机 358 ms):在主线程外解,要推的那份也在主线程外编码
    /// (超出额度时得边编码边裁);合并照旧在主线程上,上一次做完再做下一次。
    private func settle() {
        guard CloudSyncChannel.isEnabled(.settings, defaults: defaults) else { return }
        let previous = settleTask
        settleTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            let stored = defaults.data(forKey: CloudKVSKey.releaseCategories)
            let remote = await Task.detached(priority: .utility) { AlbumReleaseCategoryStore.SyncDocument.decode(stored) }.value
            let result = store.merge(remote ?? AlbumReleaseCategoryStore.SyncDocument())
            if result.changed {
                plog("☁️ Album categories merged from iCloud entries=\(remote?.items.count ?? 0)")
            }
            guard !isAwaitingCloudRead, result.needsPush else { return }
            let document = store.syncDocument
            let upload = await Task.detached(priority: .utility) { document.upload(over: remote) }.value
            // 编码这一会儿云端又来了新的一份:排在后面的那次合并会接着处理,别拿这一份盖掉它。
            guard let data = upload, defaults.data(forKey: CloudKVSKey.releaseCategories) == stored else { return }
            defaults.set(data, forKey: CloudKVSKey.releaseCategories)
            cloud.markChanged(key: CloudKVSKey.releaseCategories)
        }
    }
}
#endif
