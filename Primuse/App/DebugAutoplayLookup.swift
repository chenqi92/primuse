import Foundation
import PrimuseKit

#if DEBUG
/// `PRIMUSE_AUTOPLAY_SONG` 找歌(6c 单元 4,设备上看放歌要不要装模型)。歌曲模型在内存里时按整库数组找,与以前相同;
/// 不在时从曲库目录按同一条规则找(整库、库内顺序第一首标题含这一段的),不装模型。
/// `PRIMUSE_AUTOPLAY_DELAY=<秒>`:曲库可用之后再等这么久才找(看放掉之后的那一刻)。只在调试版里。
@MainActor
enum DebugAutoplayLookup {
    /// 可用之后要等多久(没设时为 nil:照以前那样马上开始找)。
    static var delayAfterUsable: Duration? {
        ProcessInfo.processInfo.environment["PRIMUSE_AUTOPLAY_DELAY"].flatMap(Double.init).map { .seconds($0) }
    }

    static func song(titleContaining needle: String, library: MusicLibrary) async -> Song? {
        await firstSong(in: library) { $0.title.lowercased().contains(needle) }
    }

    /// 整张专辑按曲序(`PRIMUSE_AUTOPLAY_QUEUE=album`),同以前的排法。
    static func albumQueue(albumTitle: String, library: MusicLibrary) async -> [Song] {
        let songs = await allSongs(in: library) { $0.albumTitle == albumTitle }
        return songs.sorted { ($0.trackNumber ?? 0, $0.title) < ($1.trackNumber ?? 0, $1.title) }
    }

    private static func firstSong(in library: MusicLibrary, where matches: @escaping @Sendable (Song) -> Bool) async -> Song? {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        return try? await reader.read { catalog -> Song? in
            var found: Song?
            try catalog.forEachSong(.everything) { _, song in
                guard matches(song) else { return true }
                found = song
                return false
            }
            return found
        }
    }

    private static func allSongs(in library: MusicLibrary, where matches: @escaping @Sendable (Song) -> Bool) async -> [Song] {
        guard let reader = PlaybackCatalogAccess.reader(for: library) else { return [] }
        return (try? await reader.read { catalog -> [Song] in
            var songs: [Song] = []
            try catalog.forEachSong(.everything) { _, song in
                if matches(song) { songs.append(song) }
                return true
            }
            return songs
        }) ?? []
    }
}
#endif

#if DEBUG && os(iOS)
import UIKit

extension DebugAutoplayLookup {
    static func geometryCover() -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600))
        return renderer.image { context in
            UIColor(red: 0.95, green: 0.1, blue: 0.2, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
            UIColor(red: 0.05, green: 0.85, blue: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 55, y: 55, width: 490, height: 490))
            UIColor.black.setFill()
            context.fill(CGRect(x: 250, y: 55, width: 100, height: 490))
            context.fill(CGRect(x: 55, y: 250, width: 490, height: 100))
            UIColor.white.setFill()
            context.fill(CGRect(x: 275, y: 275, width: 50, height: 50))
        }
    }

    /// 多首曲目用独立的临时素材。未提供封面时，也能测队列与切歌后的占位状态。
    static func prepareAlbum(track: Int, player: AudioPlayerService, library: MusicLibrary) async {
        struct Album: Decodable {
            let titles: [String]
            let artist: String
            let album: String
            let lyrics: String
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AlbumEvidence")
        let longQueue = ProcessInfo.processInfo.environment["PRIMUSE_EVIDENCE_LONG_QUEUE"] == "1"
        let data = longQueue ? nil : try? Data(contentsOf: directory.appendingPathComponent("metadata.json"))
        let album = data.flatMap { try? JSONDecoder().decode(Album.self, from: $0) }
        let titles = Array((album?.titles ?? []).prefix(16))
        let lyrics = album?.lyrics ?? "[00:00.00]A paper lantern follows the quiet river"
        let tracks = titles.isEmpty ? (1...(longQueue ? 16 : 8)).map { "Track \($0)" } : titles
        let sharedCover = longQueue ? geometryCover().pngData() : nil
        var songs: [Song] = []
        let first = tracks.indices.contains(track) ? track : 0
        for index in [first] + tracks.indices.filter({ $0 != first }) {
            let id = longQueue ? "queue-evidence-\(index)" : "album-evidence-\(index)"
            let url = directory.appendingPathComponent(String(index))
            var cover: String?
            if let data = sharedCover ?? (try? Data(contentsOf: url.appendingPathExtension("png"))) {
                cover = await MetadataAssetStore.shared.storeCover(data, for: id)
            }
            _ = await MetadataAssetStore.shared.cacheLyrics(LyricsParser.parse(lyrics), forSongID: id, force: true)
            songs.append(Song(id: id, title: tracks[index], albumTitle: album?.album ?? "Album",
                              artistName: album?.artist ?? "Fixture",
                              duration: 236, fileFormat: .wav, filePath: url.appendingPathExtension("wav").path,
                              sourceID: "now-playing-transition-fixture", coverArtFileName: cover, lyricsText: lyrics))
        }
        library.addSongs(songs)
        player.setQueue(songs)
        player.currentSong = songs.first
        player.duration = 236
        player.currentTime = 84
        player.isPlaying = false
    }
}
#endif
