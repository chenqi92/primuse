import CloudKit
import PrimuseKit

extension CloudKitSyncService {
    /// 服务器上还没有的音源。同步没在跑的时候(iCloud 没登录、开关关着)新加的,当时没有地方排队;首次上传又只做一次,
    /// 以后不去编辑它就一直传不上去,别的设备永远看不到。每次启动补传;服务器上其实已经有时按修改时间合并。
    /// 电视不补:它的源来自 iPhone / Mac 的快照,不知道哪些源在那边单独关掉了同步。
    func sourceIDsMissingFromServer() -> [String] {
        #if os(tvOS)
        return []
        #else
        loadSystemFieldsCacheIfNeeded()
        // 不管在哪个区存过都算有:退出家人共享后,主人共享来的源不该传进自己的 iCloud。
        let prefix = "\(RecordType.musicSource)/"
        let known = Set(systemFieldsCache.keys.compactMap { key in key.range(of: prefix).map { String(key[$0.upperBound...]) } })
        return sourcesStore.sources.filter { !known.contains($0.id) && sourcesStore.isCloudSyncEligible($0) }.map(\.id)
        #endif
    }

    #if !os(tvOS)
    /// 恢复了一个源,把它传上去,别的设备才会跟着恢复。刚打开 App 就点了恢复时同步还没起来,先记下,起来以后补传:
    /// 本机的删除记录这时已经没有了,服务器上又有这条,上面那次补传看不出它还没传。电视上没有恢复这一步。
    func sendRestoredSource(id: String, defaults: UserDefaults = .standard) {
        guard let source = sourcesStore.source(id: id),
              sourcesStore.removalReachesOtherDevices(source, defaults: defaults) else { return }
        enqueueOrDefer(recordType: RecordType.musicSource, ids: [id])
    }
    #endif
}
