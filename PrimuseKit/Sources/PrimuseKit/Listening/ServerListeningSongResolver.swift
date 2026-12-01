import Foundation

/// 把服务端统计里的一条（远端曲目 ID、可选的内容信息）认成曲库里的歌。
///
/// 从 `HomeListeningRanking.serverRanks` 里原样搬出来，让首页的服务端榜和合并统计用同一份认歌规则，
/// 不写第二份：先按服务端给的歌曲 ID，再按「文件名去掉扩展名 = 远端曲目 ID」认本来源的歌，
/// 都认不出时歌曲 ID 照旧用服务端给的，连这个也没有就用「来源 ID:远端 ID」。
public struct ServerListeningSongResolver: Sendable {
    public let sourceID: String
    // crash-pattern: allow library-array-property 只含统计里出现过的那几首（调用方按统计内容从目录里筛过），随一次计算存活
    public let songsByID: [String: Song]
    // crash-pattern: allow library-array-property 同上，只是按文件名认出的那几首
    private let songsByRemoteID: [String: Song]

    /// `librarySongs` 可以只是播放记录和服务端统计里用到的那几首。
    /// 遍历中任务被取消时返回 nil。
    public init?(sourceID: String, librarySongs: [Song]) {
        var byID: [String: Song] = [:]
        var byRemoteID: [String: Song] = [:]
        for (position, song) in librarySongs.enumerated() {
            if position.isMultiple(of: 256), withUnsafeCurrentTask(body: { $0?.isCancelled == true }) {
                return nil
            }
            byID[song.id] = song
            if song.sourceID == sourceID {
                let remoteID = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                if !remoteID.isEmpty, byRemoteID[remoteID] == nil {
                    byRemoteID[remoteID] = song
                }
            }
        }
        self.sourceID = sourceID
        songsByID = byID
        songsByRemoteID = byRemoteID
    }

    public func resolve(_ remoteTrackID: String, _ content: ServerListeningContent?) -> (id: String, song: Song?) {
        if let contentID = content?.songID, let matched = songsByID[contentID] {
            return (matched.id, matched)
        }
        if let matched = songsByRemoteID[remoteTrackID] {
            return (matched.id, matched)
        }
        if let contentID = content?.songID, !contentID.isEmpty {
            return (contentID, nil)
        }
        return ("\(sourceID):\(remoteTrackID)", nil)
    }
}
