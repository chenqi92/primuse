import PrimuseKit
import SwiftUI

/// 单文件有声书（如整本 M4B / M4A / MP3）的详情页主体：
/// 自动解析当前播放器、已生成或本机/离线缓存文件内嵌的章节列表，支持按章节浏览与一键跳转播放，
/// 若有书签也会顺带列出；找不到章节时退回显示单文件曲目行，保证完整操作入口不缺失。
struct SpokenWordSingleFileDetailBody<Header: View, FallbackRow: View>: View {
    let book: SpokenWordBook
    let item: SpokenWordBookItem
    let song: Song
    var serverChapters: [MediaChapter] = []
    @ViewBuilder var header: () -> Header
    @ViewBuilder var fallbackRow: () -> FallbackRow

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(\.openURL) private var openURL
    private struct EmbeddedSource: Equatable {
        let songID: String
        let revision: Int
    }

    @State private var embedded: (source: EmbeddedSource, chapters: [MediaChapter])?

    private var tint: Color { ListeningSpace.spokenWord.tint }

    private var inset: CGFloat {
        #if os(macOS)
        PMSpace.xxxl
        #else
        16
        #endif
    }

    private var preferredChapters: [MediaChapter] {
        if player.currentSong?.id == song.id, !player.spokenWordChapters.isEmpty {
            return player.spokenWordChapters
        }
        if let generated = library.generatedChapters(for: song.id), !generated.isEmpty {
            return generated
        }
        return serverChapters
    }

    var body: some View {
        let _ = library.generatedChaptersRevision
        let preferred = preferredChapters
        let source = preferred.isEmpty
            ? EmbeddedSource(songID: song.id, revision: sourceManager.offlineAudioSnapshotRevision) : nil
        let chapters = if let source, let embedded, embedded.source == source { embedded.chapters } else { preferred }
        let isCurrentSong = player.currentSong?.id == song.id
        let rows: [SpokenWordSingleFileChapterRow] = if isCurrentSong, !player.spokenWordChapters.isEmpty {
            SpokenWordSingleFileChapterPolicy.rows(
                from: chapters,
                totalDuration: max(item.duration, song.duration),
                activeChapterIndex: player.currentChapterIndex,
                isFinished: item.isFinished
            )
        } else {
            SpokenWordSingleFileChapterPolicy.rows(
                from: chapters,
                totalDuration: max(item.duration, song.duration),
                playbackPosition: item.position,
                isFinished: item.isFinished
            )
        }
        let bookmarks = SpokenWordStore.shared.bookmarks(forSongID: song.id)
        let isPlayingThisSong = player.isPlaying && isCurrentSong

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header()
                    .padding(.horizontal, inset)
                    .padding(.vertical, 16)

                if !rows.isEmpty {
                    sectionHeader(titleKey: "chapters_title", count: rows.count)
                    ForEach(rows) { row in
                        chapterButton(row, isPlayingSong: isPlayingThisSong)
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .padding(.horizontal, inset)
                            .overlay(alignment: .bottom) {
                                Divider()
                                    .padding(.leading, inset + 40)
                                    .padding(.trailing, inset)
                            }
                    }
                } else {
                    fallbackRow()
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .padding(.horizontal, inset)
                        .overlay(alignment: .bottom) {
                            Divider()
                                .padding(.leading, inset + 40)
                                .padding(.trailing, inset)
                        }
                }

                if !bookmarks.isEmpty {
                    sectionHeader(titleKey: "spoken_word_bookmarks_title", count: bookmarks.count)
                        .padding(.top, 16)
                    ForEach(bookmarks) { bookmark in
                        bookmarkRow(bookmark)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, inset)
                            .overlay(alignment: .bottom) {
                                Divider()
                                    .padding(.leading, inset + 40)
                                    .padding(.trailing, inset)
                            }
                    }
                }
            }
        }
        .accessibilityIdentifier("spokenWord.chapters")
        .pmExtendsUnderVerticalBar()
        .task(id: source) {
            guard let source, !Task.isCancelled else { return }
            let url = await AudioClipExporter.onDeviceFile(for: song, sourceManager: sourceManager)
            guard !Task.isCancelled else { return }
            guard let url else {
                embedded = nil
                return
            }
            let parsed = await Task.detached(priority: .userInitiated) {
                MediaChapter.embeddedChapters(inLocalFile: url)
            }.value
            guard !Task.isCancelled else { return }
            embedded = (source, parsed)
        }
    }

    private func sectionHeader(titleKey: LocalizedStringKey, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(titleKey)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: "\(count)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, inset)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private func chapterButton(_ row: SpokenWordSingleFileChapterRow, isPlayingSong: Bool) -> some View {
        HStack(spacing: 10) {
            Button {
                SpokenWordBookSupport.play(
                    book,
                    songs: [song],
                    from: song.id,
                    at: row.chapter.startTime,
                    player: player
                )
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        if row.isCompleted {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.secondary)
                        } else if row.isCurrent && isPlayingSong {
                            Image(systemName: "waveform")
                                .foregroundStyle(tint)
                        } else {
                            Text(verbatim: "\(row.index + 1)")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(row.isCurrent ? tint : .secondary)
                        }
                    }
                    .frame(minWidth: 28, alignment: .center)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(row.chapter.title)
                                .font(.body)
                                .foregroundStyle(row.isCurrent ? tint : (row.isCompleted ? .secondary : .primary))
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: ChapterTimeFormatter.string(from: row.chapter.startTime))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let duration = row.duration, duration > 0 {
                                Text(verbatim: "· \(ChapterTimeFormatter.string(from: duration))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if row.isCurrent {
                            SpokenWordCurrentChapterProgressView(
                                songID: song.id,
                                chapterStart: row.chapter.startTime,
                                chapterDuration: row.duration,
                                fallbackPosition: item.position,
                                tint: tint
                            )
                            .frame(maxWidth: 200)
                        }
                    }
                }
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let link = row.chapter.webURL {
                Button {
                    openURL(link)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.subheadline)
                        .foregroundStyle(tint)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("chapter_open_link"))
            }
        }
    }

    private func bookmarkRow(_ bookmark: SpokenWordBookmark) -> some View {
        Button {
            SpokenWordBookSupport.play(
                book,
                songs: [song],
                from: song.id,
                at: bookmark.position,
                player: player
            )
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "bookmark.fill")
                    .font(.footnote)
                    .foregroundStyle(tint)
                    .frame(minWidth: 28, alignment: .center)
                Text(bookmark.title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: ChapterTimeFormatter.string(from: bookmark.position))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) {
                SpokenWordStore.shared.removeBookmark(id: bookmark.id, songID: song.id)
            } label: {
                Label("delete", systemImage: "trash")
            }
        }
    }
}

/// 仅由这个小视图读取 `player.currentTime`，避免单文件有声书播放时每一拍重建页头、全部章节行与书签。
private struct SpokenWordCurrentChapterProgressView: View {
    let songID: String
    let chapterStart: TimeInterval
    let chapterDuration: TimeInterval?
    let fallbackPosition: TimeInterval?
    let tint: Color

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let position = player.currentSong?.id == songID ? player.currentTime : fallbackPosition
        let progress = SpokenWordSingleFileChapterPolicy.chapterProgress(
            position: position,
            chapterStart: chapterStart,
            chapterDuration: chapterDuration
        )
        if progress > 0 {
            SpokenWordProgressBar(value: progress, tint: tint)
        }
    }
}

/// 书详情页里的一条曲目章节行（供多文件章节列表与单文件无内嵌章节时的兜底行复用）。
struct SpokenWordBookChapterRowButton: View {
    let book: SpokenWordBook
    let songs: [Song] // crash-pattern: allow library-array-property bounded chapters of a single audiobook
    let song: Song?
    let index: Int
    let item: SpokenWordBookItem
    var presentedChapter: SpokenWordChapterPresentation.Chapter? = nil
    var displayNumber: Int? = nil

    @Environment(AudioPlayerService.self) private var player

    private var store: SpokenWordStore { SpokenWordStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let volumeHeader = presentedChapter?.volumeHeader {
                Text(verbatim: volumeHeader)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, index == 0 ? 4 : 18)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
            Button {
                SpokenWordBookSupport.play(book, songs: songs, from: item.id, player: player)
            } label: {
                SpokenWordChapterItemRow(
                    item: item,
                    number: displayNumber ?? (index + 1),
                    isResumeItem: item.id == book.resumeItemID && book.canContinue,
                    isPlaying: player.isPlaying && player.currentSong?.id == item.id,
                    isRepeating: player.isRepeatingSpokenWordItem(id: item.id),
                    displayTitle: presentedChapter?.displayTitle
                )
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .loadsOfflineAudioSnapshot(for: song)
            .contextMenu {
                chapterContextMenu
            }
        }
    }

    @ViewBuilder
    private var chapterContextMenu: some View {
        let repeating = player.isRepeatingSpokenWordItem(id: item.id)
        Button {
            if let songIndex = songs.firstIndex(where: { $0.id == item.id }) {
                player.playSpokenWordBookRepeating(songs: songs, startingAt: songIndex, bookID: book.id)
            }
        } label: {
            Label(
                String(localized: repeating
                    ? "spoken_word_repeat_chapter_stop"
                    : "spoken_word_repeat_chapter_play"),
                systemImage: "repeat.1"
            )
        }
        Button {
            store.markFinished(!item.isFinished, songIDs: [item.id])
        } label: {
            Label(
                item.isFinished
                    ? String(localized: "spoken_word_mark_unfinished")
                    : String(localized: "spoken_word_mark_finished"),
                systemImage: item.isFinished ? "circle" : "checkmark.circle"
            )
        }
        Button {
            // Everything before this chapter counts as
            // heard: the usual way to pick up a series
            // that was started elsewhere.
            let earlier = book.items.prefix(index).map(\.id)
            store.markFinished(true, songIDs: Array(earlier))
        } label: {
            Label(
                String(localized: "spoken_word_mark_previous_finished"),
                systemImage: "checkmark.circle.badge.questionmark"
            )
        }
        .disabled(index == 0)
        if item.position != nil {
            Button(role: .destructive) {
                store.clearPosition(forSongID: item.id)
            } label: {
                Label(
                    String(localized: "spoken_word_clear_progress"),
                    systemImage: "arrow.counterclockwise"
                )
            }
        }
        if let song {
            SongOfflineMenuSection(song: song)
        }
    }
}

struct SpokenWordChapterItemRow: View {
    let item: SpokenWordBookItem
    let number: Int
    let isResumeItem: Bool
    let isPlaying: Bool
    var isRepeating = false
    var displayTitle: String? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                if item.isFinished {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else if isPlaying {
                    Image(systemName: "waveform")
                        .foregroundStyle(ListeningSpace.spokenWord.tint)
                } else {
                    Text("\(number)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: 28, alignment: .center)

            VStack(alignment: .leading, spacing: 4) {
                let titleLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                titleLayout {
                    Text(verbatim: displayTitle ?? item.title)
                        .font(.body)
                        .foregroundStyle(isPlaying ? ListeningSpace.spokenWord.tint : (item.isFinished ? .secondary : .primary))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isRepeating {
                        Image(systemName: "repeat.1")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ListeningSpace.spokenWord.tint)
                            .accessibilityLabel(Text("spoken_word_repeat_chapter"))
                    }
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if isResumeItem {
                    Text("spoken_word_resume_here")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ListeningSpace.spokenWord.tint)
                }
                if item.isInProgress {
                    SpokenWordProgressBar(value: item.fractionComplete, tint: ListeningSpace.spokenWord.tint)
                        .frame(maxWidth: 200)
                }
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        if item.isInProgress, let position = item.position, item.duration > 0 {
            return String(
                format: String(localized: "spoken_word_remaining_format"),
                ChapterTimeFormatter.string(from: max(0, item.duration - position))
            )
        }
        return item.duration > 0 ? ChapterTimeFormatter.string(from: item.duration) : ""
    }
}
