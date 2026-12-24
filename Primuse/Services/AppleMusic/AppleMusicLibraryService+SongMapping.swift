import CryptoKit
import Foundation
import MusicKit
import PrimuseKit

extension AppleMusicLibraryService {
    nonisolated struct ProjectedSong: Sendable {
        let item: MusicKit.Song
        let identity: AppleMusicTrackIdentity
        let song: PrimuseKit.Song
        let localID: UInt64?
        let restriction: AppleMusicPlaybackRestriction?
    }

    /// 同一首歌只解一次播放参数。在后台直接填播放索引，不另存全库的身份数组。
    @concurrent
    nonisolated static func projectLibrary(
        _ items: [MusicKit.Song],
        mergingInto existing: AppleMusicTrackIdentityIndex,
        progress: @MainActor @Sendable () -> Void,
        project: @Sendable (MusicKit.Song) -> ProjectedSong?
    ) async throws -> (
        cache: [String: MusicKit.Song], index: AppleMusicTrackIdentityIndex,
        songs: [PrimuseKit.Song], matches: [String: UInt64],
        restrictions: [String: AppleMusicPlaybackRestriction]
    ) {
        var cache: [String: MusicKit.Song] = [:]
        var index = existing
        var songs: [PrimuseKit.Song] = []
        var matches: [String: UInt64] = [:]
        var restrictions: [String: AppleMusicPlaybackRestriction] = [:]
        var cursor: Int?
        repeat {
            let batch = try await AppleMusicMediaLibraryGate.readBatch(items, from: cursor, projecting: project)
            for row in batch.values {
                cache[row.identity.itemID] = row.item
                index.upsert(row.identity)
                songs.append(row.song)
                if let localID = row.localID { matches[row.song.id] = localID }
                if let restriction = row.restriction { restrictions[row.song.id] = restriction }
            }
            cursor = batch.next
            await progress()
            try Task.checkCancellation()
        } while cursor != nil
        return (cache, index, songs, matches, restrictions)
    }

    nonisolated struct PlaylistTrack: Sendable {
        let itemID: String
        let item: MusicKit.Song
        let songID: String
        let playlistOnlySong: PrimuseKit.Song?
    }

    /// 资料库中已有的曲目只需取得规范 ID，避免展开一个大歌单时再读一遍所有元数据。
    nonisolated static func projectPlaylistTrack(
        _ track: MusicKit.Track,
        canonical: [String: MusicKit.Song], identities: AppleMusicTrackIdentityIndex,
        librarySongIDs: Set<String>
    ) -> PlaylistTrack? {
        guard case let .song(item) = track else { return nil }
        let itemID = item.id.rawValue
        let resolved = canonicalItem(item, canonical: canonical, identities: identities)
        let songID = primuseSongID(forItemID: resolved.id.rawValue)
        return PlaylistTrack(
            itemID: itemID, item: item, songID: songID,
            playlistOnlySong: librarySongIDs.contains(songID) ? nil : toPrimuseSong(resolved)
        )
    }

    nonisolated static func canonicalItem(
        _ item: MusicKit.Song,
        canonical: [String: MusicKit.Song], identities: AppleMusicTrackIdentityIndex
    ) -> MusicKit.Song {
        if let exact = canonical[item.id.rawValue] { return exact }
        guard let matched = identities.canonicalID(for: trackIdentity(item)) else { return item }
        return canonical[matched] ?? item
    }

    /// MusicKit 的 `AudioVariant` → PrimuseKit 的同名枚举。MusicKit 那个类型不是
    /// `CaseIterable` 也没有稳定 rawValue 可直接转，只能逐个对。将来 Apple 加了
    /// 新档位会落到 nil 被丢掉，不会把未知值当成有损。
    nonisolated static func mapAudioVariants(_ variants: [MusicKit.AudioVariant]?) -> [PrimuseKit.AudioVariant]? {
        guard let variants, !variants.isEmpty else { return nil }
        let mapped: [PrimuseKit.AudioVariant] = variants.compactMap { variant in
            switch variant {
            case .dolbyAtmos: .dolbyAtmos
            case .dolbyAudio: .dolbyAudio
            case .highResolutionLossless: .highResolutionLossless
            case .lossless: .lossless
            case .lossyStereo: .lossyStereo
            default: nil
            }
        }
        return mapped.isEmpty ? nil : mapped
    }

    /// MusicKit.Song → PrimuseKit.Song 映射。
    /// - songID 用 sha256(sourceID + AppleMusicID) — 跟 NAS 歌的 id 算法一致,
    ///   保证全局唯一且稳定 (同一首 Apple Music 歌每次 sync 都得到同一个 id)。
    /// - fileFormat: 由 `audioVariants` 推出来 —— 有无损档就是 ALAC, 否则是 AAC,
    ///   这一层归类是确定的。查不到 variants 时 (资料库曲目不带这个扩展属性,
    ///   或者请求没带 `.properties = [.audioVariants]`) 仍回落到 `.aac`。
    ///   采样率 / 位深一律留空:Apple 只公布档位的「最高」值,逐曲的真实数值拿不到,
    ///   硬填会让规格行和排序变成另一种假话。
    nonisolated static func toPrimuseSong(_ s: MusicKit.Song) -> PrimuseKit.Song {
        let sourceID = Self.systemSourceID
        let amID = s.id.rawValue
        let songID = hashSongID(sourceID: sourceID, path: amID)
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: s.albums?.first?.artistName,
            trackArtistName: s.artistName
        )
        let sourceArtistNames = s.artists?.map(\.name).reduce(into: [String]()) {
            result, name in
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  !result.contains(where: {
                    $0.caseInsensitiveCompare(name) == .orderedSame
                  }) else { return }
            result.append(name)
        } ?? []
        let variants = Self.mapAudioVariants(s.audioVariants)
        return PrimuseKit.Song(
            id: songID,
            title: s.title,
            albumTitle: s.albumTitle,
            artistName: s.artistName,
            sourceArtistNames: sourceArtistNames.isEmpty ? nil : sourceArtistNames,
            albumArtistName: albumArtist,
            trackNumber: s.trackNumber,
            discNumber: s.discNumber,
            duration: s.duration ?? 0,
            fileFormat: variants?.impliedFileFormat ?? .aac,
            filePath: amID,
            sourceID: sourceID,
            fileSize: 0,
            bitRate: nil,
            sampleRate: nil,
            bitDepth: nil,
            genre: s.genreNames.first,
            year: s.releaseDate.flatMap {
                Calendar.current.component(.year, from: $0)
            },
            lastModified: nil,
            dateAdded: s.libraryAddedDate ?? Date(),
            // Apple Music 的封面是动态 CDN URL (mzstatic.com), 没有本地文件;
            // CachedArtworkView 会识别 coverRef 里带 :// 走 URL 加载分支
            // (见 CachedArtworkView.swift Case 1)。600×600 在大屏 / mini /
            // accessory 都够清晰。
            coverArtFileName: s.artwork?.url(width: 600, height: 600)?.absoluteString,
            lyricsFileName: nil,
            audioVariants: variants,
            contentMetadata: s.artists.flatMap { artists in
                let credits = artists.compactMap { TrackArtistCredit(sourceArtistID: $0.id.rawValue, name: $0.name) }
                return credits.isEmpty ? nil : SongContentMetadata(artistCredits: credits)
            }
        )
    }

    /// 系统播放器正在放、却只给了歌名和副标题的条目:曲库里有这一首就用那一行,没有就照系统给的
    /// 显示(见 `isNameOnly`)。
    func song(namedByEntry title: String, subtitle: String?, artworkURL: @autoclosure () -> String?) -> PrimuseKit.Song {
        librarySong(namedByEntry: title, subtitle: subtitle) ?? PrimuseKit.Song(
            id: Self.hashSongID(sourceID: Self.systemSourceID, path: "entry:\(title)\n\(subtitle ?? "")"),
            title: title, artistName: subtitle, fileFormat: .aac, filePath: "",
            sourceID: Self.systemSourceID, coverArtFileName: artworkURL()
        )
    }

    /// 曲库里叫这个名字的那一行。索引第一次用到才开始建,建好之前答不上来,过一会儿再问。
    func librarySong(namedByEntry title: String, subtitle: String?) -> PrimuseKit.Song? {
        libraryRows.rowID(named: title, subtitle: subtitle, in: library).flatMap { library.song(id: $0) }
    }

    /// 只有系统给的歌名、没有 MusicKit ID 的条目:能显示,不能播放,也不在曲库和队列里。
    nonisolated static func isNameOnly(_ song: PrimuseKit.Song) -> Bool {
        song.sourceID == systemSourceID && song.filePath.isEmpty
    }

    /// 一个 MusicKit 条目投影成 Primuse 歌曲后的 ID(和 `toPrimuseSong` 同一算法)。
    nonisolated static func primuseSongID(forItemID itemID: String) -> String {
        hashSongID(sourceID: systemSourceID, path: itemID)
    }

    /// 跟项目里其他 scanner 一样的 song.id 算法 — sha256(sourceID:path) 前 16 字节 hex。
    nonisolated private static func hashSongID(sourceID: String, path: String) -> String {
        let hash = SHA256.hash(data: Data("\(sourceID):\(path)".utf8))
        return hash.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
