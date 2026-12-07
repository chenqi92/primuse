import CryptoKit
import Foundation
import MusicKit
import PrimuseKit

extension AppleMusicLibraryService {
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
