import Foundation
import PrimuseKit

extension AppServices {
    var appleMusicSourceRecord: MusicSource {
        MusicSource(
            id: AppleMusicSourcePolicy.sourceID,
            name: "Apple Music",
            type: .appleMusic,
            authType: .none,
            isEnabled: true,
            songCount: 0
        )
    }

    /// 用户在"添加源"里选了 Apple Music:授权之后建源并立刻开始同步。这个源
    /// 没有主机、目录或凭据要填 —— 添加它本身就是"授权 + 开始同步"。
    func installAppleMusicSource() {
        sourcesStore.upsert(appleMusicSourceRecord)
        startAppleMusicSourceSync()
    }

    /// 源记录已经由调用方写进 SourcesStore, 这里只负责让同步立刻跑起来。
    func startAppleMusicSourceSync() {
        musicLibrary.updateAppleMusicSourceInstalled(true)
        appleMusicLibrary.sync()
    }
}
