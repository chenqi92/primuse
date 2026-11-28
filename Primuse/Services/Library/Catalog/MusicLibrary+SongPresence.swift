import Foundation
import PrimuseKit

// MARK: - 「这首还在不在曲库里」只读 id(歌曲模型不在内存里时,歌单与最近播放的清理用)

extension MusicLibrary {
    /// 歌单成员与最近播放的清理在模型不在内存里时问的「这些 id 还在不在曲库里」:没有本机移除的歌时,答案只看 id
    /// (待写登记里路上的改动先算,改名而来的按旧 id 查,其余读目录的源那一列),不按 id 把整首歌解出来 —— 一份几千首的
    /// 歌单整遍核对时那要在主线程上解几千行(S7a 量过:10 万首 247 ms,50 万首 766 ms)。与解出整首再看在不在的答案
    /// 相同(同一个按 id 的解析,`LibraryCatalogSongLookup.sourceIDs(ids:)`)。
    ///
    /// nil:这条捷径此刻不用 —— 有本机移除的歌(要按身份筛、留着的那一份也算在),或者目录此刻答不了;调用方照旧按整首
    /// 读(那条路答不了就什么都不清)。
    func presentSongIDsOutsideTheModel(_ ids: [String]) -> Set<String>? {
        guard deviceLocalExcludedSongIdentities.isEmpty, deviceLocalExcludedSongsByID.isEmpty,
              let lookup = lookupOutsideTheModel else { return nil }
        do {
            let sources = try lookup.sourceIDs(ids: ids)
            return Set(zip(ids, sources).compactMap { id, source in source == nil ? nil : id })
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }
}
