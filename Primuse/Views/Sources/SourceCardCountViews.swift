import PrimuseKit
import SwiftUI

/// 有声书源的卡片按「几本书、几章」计数，别的源按歌曲数。
/// 有声书源：源类型本身就是有声书服务器（Audiobookshelf、Ting Reader），或整个源的内容类型设成了有声书。
@MainActor
enum SourceCardCountStyle {
    static func countsBooks(_ source: MusicSource) -> Bool {
        source.type.declaredListeningContentKind == .spokenWord
            || SpokenWordStore.shared.wholeSourceKind(sourceID: source.id) == .spokenWord
    }
}

/// 卡片数字条打头的计数：歌曲数；有声书源换成书数、章数两格，书在前。
/// 扫描中显示已经扫到的条数，扫完回到曲库里的数目。停用的源不归书，书数写「—」，章数用源自己记的条数。
/// 只有这一小块订阅扫描进度，卡片其余部分不跟着每帧重建。
struct SourceSongCountMetric: View {
    let source: MusicSource

    @Environment(ScanService.self) private var scanService
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        let scanning = scanService.scanStates[source.id]
        let scanned = scanning.flatMap { $0.isScanning || $0.canResume ? $0.scannedCount : nil }
        if SourceCardCountStyle.countsBooks(source) {
            let counts = LibraryCountsModel.spokenWordCounts(sourceID: source.id, in: library)
            SourceMetricTile(
                value: counts.map { $0.books.formatted() } ?? "—",
                label: String(localized: "source_card_metric_books"),
                alignment: .center
            )
            SourceMetricSeparator()
            SourceMetricTile(
                value: (scanned ?? counts?.chapters ?? source.songCount).formatted(),
                label: String(localized: "chapters_title"),
                alignment: .center
            )
        } else {
            SourceMetricTile(
                value: (scanned ?? source.songCount).formatted(),
                label: String(localized: "tab_songs"),
                alignment: .center
            )
        }
    }
}

/// 数字条里两格之间的细竖线。
struct SourceMetricSeparator: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 0.5, height: 26)
            .accessibilityHidden(true)
    }
}

/// Mac 卡片那行字打头的计数：「几首歌」；有声书源写「几本书 · 几章」，还数不出书（如源停用了）时只写章数。
struct SourceCardCountText: View {
    let source: MusicSource
    let songCount: Int

    @Environment(MusicLibrary.self) private var library

    var body: some View {
        if SourceCardCountStyle.countsBooks(source) {
            if let counts = LibraryCountsModel.spokenWordCounts(sourceID: source.id, in: library) {
                Text("source_card_book_count \(counts.books)")
                Text(verbatim: "·")
                Text("spoken_word_chapter_count \(counts.chapters)")
            } else {
                Text("spoken_word_chapter_count \(songCount)")
            }
        } else {
            Text("source_card_song_count \(songCount)")
        }
    }
}
