import PrimuseKit
import SwiftUI

/// 有声书源的卡片和概览按「几本书、几章」计数，别的源按歌曲数。
/// 有声书源：源类型本身就是有声书服务器（Audiobookshelf、Ting Reader），或整个源的内容类型设成了有声书。
@MainActor
enum SourceCardCountStyle {
    static func countsBooks(_ source: MusicSource) -> Bool {
        source.type.declaredListeningContentKind == .spokenWord
            || SpokenWordStore.shared.wholeSourceKind(sourceID: source.id) == .spokenWord
    }
}

/// 卡片和概览共用内容计数。停用的源不归书，书数写「—」，章数用源自己记的条数。
struct SourceSongCountMetric: View {
    enum Placement { case card, overview }

    let source: MusicSource
    var placement: Placement = .card

    @Environment(MusicLibrary.self) private var library

    private var alignment: HorizontalAlignment { placement == .card ? .center : .leading }

    var body: some View {
        if SourceCardCountStyle.countsBooks(source) {
            let counts = LibraryCountsModel.spokenWordCounts(sourceID: source.id, in: library)
            SourceMetricTile(
                value: counts.map { $0.books.formatted() } ?? "—",
                label: String(localized: "source_card_metric_books"),
                alignment: alignment
            )
            if placement == .card { SourceMetricSeparator() }
            scanCount(counts?.chapters ?? source.songCount, label: String(localized: "chapters_title"))
        } else {
            scanCount(source.songCount, label: String(localized: "tab_songs"))
            if placement == .overview { SourceAlbumArtistMetrics(source: source) }
        }
    }

    private func scanCount(_ settled: Int, label: String) -> some View {
        SourceScanStateReader(sourceID: source.id) { scanning in
            let scanned = scanning.flatMap { $0.isScanning || $0.canResume ? $0.scannedCount : nil }
            SourceMetricTile(value: (scanned ?? settled).formatted(), label: label, alignment: alignment)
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
