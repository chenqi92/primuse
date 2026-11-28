#if os(iOS) || os(macOS)
import Foundation
import PrimuseKit

/// 设备互传接收一侧收完文件之后要在曲库里找的歌(U12):收到(或换掉)歌词文件时清哪些歌的歌词缓存、删掉一个文件时
/// 先让播放队列放开哪些歌。模型在内存里时同原来在整库数组上筛;不在时问曲库目录(同一条规则、同一个先后),
/// 目录读不了或读失败时占用模型再筛;还是答不了就是 nil —— 什么都不清、不动队列,不当成「没有这样的歌」。
@MainActor
enum WiFiTransferReceivedSongs {
    /// 收到的歌词文件的主干(去掉扩展名的路径)对得上的歌:同原来 `URL(fileURLWithPath:).deletingPathExtension().path`。
    nonisolated static func lyricsStem(ofPath path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().path
    }

    /// 这个源里文件名主干在 `stems` 里的歌的 id,库内顺序(源停用了也算,同在 `songs` 整库上筛)。
    static func songIDs(withLyricsStems stems: Set<String>, sourceID: String, library: MusicLibrary) async -> [String]? {
        guard !stems.isEmpty else { return [] }
        func memory() -> [String] {
            // crash-pattern: allow legacy-library-api 只在模型在内存里时(原来的读法;放掉了先占用模型装回来)
            library.songs.filter { $0.sourceID == sourceID && stems.contains(lyricsStem(ofPath: $0.filePath)) }.map(\.id)
        }
        if library.isReady { return memory() }
        if let reader = library.readableCatalogReader {
            do {
                return try await reader.read { catalog in
                    try catalog.songIDs(sourceID: sourceID, wherePath: { stems.contains(lyricsStem(ofPath: $0)) })
                }
            } catch {
                plog("📡 Wi-Fi transfer lyrics lookup from the catalog failed, using the song model: \(error)")
            }
        }
        return await SongModelArrayRead.read(library) { memory() }
    }

    /// 这个源里就是这个路径的歌的 id(同原来在 `songs` 上按源与路径筛)。目录查过了(失败了)、或目录读不了时用:
    /// 模型在内存里直接筛,不在时占用模型再筛,答不了是 nil。
    static func songIDs(sourceID: String, filePath: String, library: MusicLibrary) async -> [String]? {
        await SongModelArrayRead.read(library) {
            // crash-pattern: allow legacy-library-api 只在模型在内存里时(原来的读法;放掉了先占用模型装回来)
            library.songs.filter { $0.sourceID == sourceID && $0.filePath == filePath }.map(\.id)
        }
    }
}
#endif
