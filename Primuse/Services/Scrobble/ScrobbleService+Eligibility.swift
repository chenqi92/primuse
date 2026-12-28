import Foundation
import PrimuseKit

extension ScrobbleService {
    func isSourceScrobbleEnabled(sourceID: String?) -> Bool {
        guard let sourceID, !sourceID.isEmpty else { return true }
        return ScrobbleSettingsStore.shared.isSourceScrobbleEnabled(sourceID)
    }

    /// nil means a legacy record has no reliable classification yet.
    func canReport(_ entry: ScrobbleEntry) -> Bool? {
        canReport([entry]).first ?? nil
    }

    /// 一批记录各能不能上报,与输入一一对应。查歌对象与分类输入整批只取一次,
    /// 查歌每 `reportabilityBatchSize` 条一次查询;不再一条一取、一条一查。
    func canReport(_ entries: [ScrobbleEntry]) -> [Bool?] {
        guard !entries.isEmpty else { return [] }
        let lookup = songLookup()
        let inputs = spokenWordStore.classificationSnapshot
        var verdicts: [Bool?] = []
        verdicts.reserveCapacity(entries.count)
        var start = entries.startIndex
        while start < entries.endIndex {
            let chunk = entries[start..<min(entries.endIndex, start + Self.reportabilityBatchSize)]
            let wanted = chunk.filter { Self.hasMusicIdentity($0) }
            let found = wanted.isEmpty ? [] : lookup.songs(wanted.map(\.songID))
            var songs = zip(wanted, found).makeIterator()
            for entry in chunk {
                guard Self.hasMusicIdentity(entry) else { verdicts.append(false); continue }
                verdicts.append(Self.reportability(of: entry, song: songs.next()?.1, inputs: inputs))
            }
            start = chunk.endIndex
        }
        return verdicts
    }

    nonisolated static func hasMusicIdentity(_ entry: ScrobbleEntry) -> Bool {
        ListeningHistorySpacePolicy.space(
            songID: entry.songID, sourceID: entry.content?.sourceID ?? "", spokenWordSongIDs: []
        ) == .music
    }

    /// 一条记录能不能上报:`song` 是曲库里这首(查不到为 nil),`inputs` 是这一轮取的分类输入。
    /// 文件夹标成「不放进资料库」只管资料库里列不列:从文件页放的歌照旧上报,书照旧不上报。
    nonisolated static func reportability(
        of entry: ScrobbleEntry, song: Song?, inputs: SpokenWordClassificationInputs
    ) -> Bool? {
        guard hasMusicIdentity(entry) else { return false }
        if let song {
            return ListeningHistorySpacePolicy.space(
                songID: song.id, sourceID: song.sourceID, spokenWordSongIDs: []
            ) == .music && inputs.listeningKind(of: song) == .music
        }
        if let kind = inputs.overrides[entry.songID] {
            return kind == .music || (kind == .ambient && !inputs.separatesAmbient)
        }
        guard let content = entry.content else { return nil }
        return inputs.listeningKind(
            songID: entry.songID, sourceID: content.sourceID, filePath: content.filePath,
            genre: content.genre, serverLibraryID: content.serverLibraryID
        ) == .music
    }
}

/// 判定一条听歌记录能不能上报时查歌用。`ScrobbleService` 一轮判定只取一次,整理队列时一批一次查询。
struct ScrobbleSongLookup {
    /// 与输入一一对应;不在曲库里、或曲库此刻答不了的位置为 nil。
    let songs: ([String]) -> [Song?]
}

extension ScrobbleSongLookup {
    /// 曲库还答不了:只按记录里带的内容与手动归属判定。
    static var unavailable: ScrobbleSongLookup { ScrobbleSongLookup { ids in ids.map { _ in nil } } }

    /// 一首一查。
    init(single: @escaping (String) -> Song?) {
        self.init { ids in ids.map(single) }
    }

    /// 曲库目录的按 id 读法:一批一次查询;目录途中答不了时整批按查不到算(与一首一查时相同)。
    init(catalog: LibraryCatalogSongLookup?) {
        guard let catalog else {
            self = .unavailable
            return
        }
        self.init { ids in (try? catalog.songs(ids: ids)) ?? ids.map { _ in nil } }
    }
}
