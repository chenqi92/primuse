#if os(tvOS)
import SwiftUI
import PrimuseKit

/// tvOS 播放队列覆层 — 左侧大封面,右侧「接下来」列表(对应 TVQueueArtboard)。
struct TVQueueView: View {
    private struct UpNextRow: Identifiable {
        /// 这首歌在「接下来」里第几次出现。不用位置当标识:换歌后整排往前挪一格,
        /// 每一行都会被拆掉重建,焦点所在的那一行一拆,焦点就整个没了。
        let id: String
        /// 按下去跳到队列的哪一格。
        let slot: QueueRowIdentity
        let song: TVSong
        /// 第一首自动续播的相似歌曲:在它上面加分隔。
        var startsAutoplay = false
    }

    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var renderedRowCount = TVLongListPagingPolicy.pageSize
    @FocusState private var focusedRowID: String?
    /// 焦点最近停在第几行:那一行换歌后没了(它刚开始播),焦点就接到这个位置上现在的那一行。
    @State private var focusedRowIndex: Int?

    /// 只取要渲染的那几行。整条队列每次都过一遍的话,光这一步在七千首上就要
    /// 十几毫秒,而播放进度每跳一次整个 body 都要重算一遍。
    private func upNextRows(limit: Int) -> [UpNextRow] {
        guard limit > 0 else { return [] }
        var rows: [UpNextRow] = []
        rows.reserveCapacity(limit)
        let autoplayIDs = store.autoContinuationSongIDs
        var markedAutoplay = autoplayIDs.isEmpty
        var occurrences: [String: Int] = [:]
        for (position, songID) in store.queueUpNextIDs.enumerated() {
            let occurrence = occurrences[songID, default: 0]
            occurrences[songID] = occurrence + 1
            guard let song = store.song(songID) else { continue }
            var row = UpNextRow(
                id: "\(occurrence)#\(songID)",
                slot: QueueRowIdentity(position: position, songID: songID),
                song: song
            )
            if !markedAutoplay, autoplayIDs.contains(songID) {
                row.startsAutoplay = true
                markedAutoplay = true
            }
            rows.append(row)
            if rows.count >= limit { break }
        }
        return rows
    }

    var body: some View {
        let np = store.nowPlaying
        let colors = store.nowPlayingPresentationColors
        let total = store.queueUpNextIDs.count
        let shown = TVLongListPagingPolicy.clamped(limit: renderedRowCount, totalCount: total)
        let rows = upNextRows(limit: shown)
        let playing = store.nowPlayingItemText
        // 放有声书时后面几章写章节名,和播放页的目录一样。
        let chapterNames = store.spokenWordChapterNames
        ZStack {
            TVAmbientBackdrop(tint: colors.primary, tint2: colors.secondary, strength: 0.55)
            TVColor.bg.opacity(0.48).ignoresSafeArea()

            // 两栏顶端对齐:左边「正在播放」与右边「接下来」的小标题在同一条线上。
            HStack(alignment: .top, spacing: 80) {
                VStack(alignment: .leading, spacing: 0) {
                    TVEyebrow(text: PMString("ext.tv.queue.nowPlaying")).padding(.bottom, 20)
                    TVArtworkView(coverKey: np.albumID, artist: np.artist, album: np.album,
                                  songID: np.songID, coverRef: np.coverRef,
                                  tint: colors.primary, tint2: colors.secondary,
                                  glyph: np.glyph, size: 340, radius: 18)
                        .shadow(color: .black.opacity(0.5), radius: 30, y: 16)
                    Text(verbatim: playing.title).tvFont(size: 42, weight: .bold, relativeTo: .title).tracking(-0.6)
                        .foregroundStyle(TVColor.text).padding(.top, 26)
                    Text(verbatim: playing.subtitle).tvFont(.caption).foregroundStyle(TVColor.textMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 0) {
                    TVEyebrow(text: PMString("ext.tv.queue.upNext", total)).padding(.bottom, 20)
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 10) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { displayIndex, row in
                                if row.startsAutoplay {
                                    Text(String(localized: "queue_autoplay_section"))
                                        .tvFont(.meta, weight: .semibold)
                                        .foregroundStyle(TVColor.textMuted)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.top, displayIndex == 0 ? 0 : 18)
                                        .padding(.horizontal, 20)
                                }
                                queueRow(
                                    displayIndex: displayIndex,
                                    queueOffset: row.slot.position,
                                    song: row.song,
                                    title: store.queueTitle(forSongID: row.song.id, title: row.song.title, chapters: chapterNames),
                                    rowID: row.id,
                                    onFocusChanged: { focused in
                                        guard focused else { return }
                                        focusedRowIndex = displayIndex
                                        renderedRowCount = TVLongListPagingPolicy.limit(
                                            after: shown, focusedRow: displayIndex, totalCount: total
                                        )
                                    }
                                )
                                .onAppear {
                                    store.noteTVUpNextPositionShown(row.slot.position)
                                }
                            }
                        }
                        // 留出边距,否则选中行的左右描边会被竖向 ScrollView 的横向裁切切掉。
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 120).padding(.vertical, 80)
        }
        .onExitCommand { dismiss() }
        .task(id: store.currentSongID ?? store.nowPlaying.songID) {
            guard focusedRowIndex != nil else { return }
            await catchFocusAfterSongChange()
        }
    }

    /// 换歌后「接下来」少了刚开始播的那首:焦点停在它上面的话就整个落空,看不到高亮。
    /// 别的行挪了位置还是同一行,焦点不受影响,只记下它现在排第几。
    /// 新的那一行刚建出来时设的焦点可能被吞掉,没落上就再设一次。
    private func catchFocusAfterSongChange() async {
        for attempt in 0..<3 {
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 100 : 300))
            guard !Task.isCancelled else { return }
            let total = store.queueUpNextIDs.count
            let rows = upNextRows(limit: TVLongListPagingPolicy.clamped(limit: renderedRowCount, totalCount: total))
            if let focusedRowID {
                if let index = rows.firstIndex(where: { $0.id == focusedRowID }) { focusedRowIndex = index }
                return
            }
            guard let index = focusedRowIndex, !rows.isEmpty else { return }
            focusedRowID = rows[min(index, rows.count - 1)].id
        }
    }

    private func queueRow(
        displayIndex: Int,
        queueOffset: Int,
        song: TVSong,
        title: String,
        rowID: String,
        onFocusChanged: @escaping (Bool) -> Void
    ) -> some View {
        let album = store.albumOf(song)
        return TVFocusButton(radius: TVRadius.card, scale: 1.01, lift: 0,
                             action: { store.playQueueItem(at: queueOffset); dismiss() },
                             onFocusChanged: onFocusChanged,
                             focusBinding: $focusedRowID, focusID: rowID) { focused in
            HStack(spacing: 18) {
                Text("\(displayIndex + 1)").tvFont(.meta, design: .monospaced)
                    .foregroundStyle(TVColor.textGhost).frame(width: 28)
                TVArtworkView(coverKey: album?.id ?? "", artist: album?.artist ?? song.artist,
                              album: album?.title ?? "", songID: song.id, coverRef: song.coverRef,
                              tint: album?.tint ?? TVColor.brand,
                              tint2: album?.tint2 ?? .black, glyph: album?.glyph ?? "♪", size: 56, radius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).tvFont(.eyebrow)
                        .foregroundStyle(TVColor.text).lineLimit(1)
                    Text(song.artist).tvFont(.meta)
                        .foregroundStyle(TVColor.textFaint).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(TVFmt.time(store.queueDuration(for: song))).tvFont(.meta, design: .monospaced)
                    .foregroundStyle(TVColor.textFaint)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : TVColor.card)
        }
    }
}
#endif
