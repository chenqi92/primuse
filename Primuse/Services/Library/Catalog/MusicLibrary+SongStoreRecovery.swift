import Foundation
import PrimuseKit

// MARK: - 旧库写失败之后自己补上(C3)

/// 旧库(`library-songs.sqlite`)的一批写入失败之后,写入链拒绝接着写(之后的增量会落在一个缺口上),要按内存模型整份
/// 重写一次才接得上(`flushIncrementalSongStore` 的恢复写入)。以前只在几处屏障上补:进后台的快照上传(开着 iCloud
/// 同步才有)、扫描检查点、传输与导出。一直留在前台、不扫描、不开同步的会话里旧库就一直落后 —— 这期间整库快照带着歌
/// (那是设计好的兜底),放掉歌曲模型一直被拒(「store replacement pending」)。
/// 在文件所在的目录:`MusicLibrary.swift` 用到它,tvOS 编译这个目录。
extension MusicLibrary {
    #if DEBUG
    /// 测试:写失败之后等多久再补(平时 5 秒)。
    nonisolated(unsafe) static var songStoreRecoveryDelayForTesting: Duration?
    #endif

    /// `songStoreRequiresReplacement` 由假变真时(一次写失败、或者装载时就欠着整份重写):过一会儿走一次与扫描检查点相同的
    /// 落盘屏障(`persistIncrementalNowAndWait`),它看到欠着整份重写就按内存模型重写旧库。补不成(歌曲模型此刻不在内存里、
    /// 磁盘还是写不进)就留着标记,由那几处屏障照旧再补;只在由假变真时排一次,写不进时不会一直重试。
    func scheduleSongStoreRecovery(after oldValue: Bool) {
        guard songStoreRequiresReplacement, !oldValue else { return }
        #if DEBUG
        let delay = Self.songStoreRecoveryDelayForTesting ?? .seconds(5)
        #else
        let delay = Duration.seconds(5)
        #endif
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.songStoreRequiresReplacement, self.isReady else { return }
            let result = await self.persistIncrementalNowAndWait()
            let recovered = !self.songStoreRequiresReplacement
            plog("🗄️ song store recovery after a failed write: \(recovered ? "rewritten" : "still pending") result=\(result)")
        }
    }
}
