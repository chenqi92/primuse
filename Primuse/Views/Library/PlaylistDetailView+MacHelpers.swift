#if os(macOS)
import PrimuseKit
import SwiftUI

/// 歌曲与待匹配条目都按当前显示顺序编号。
struct MacPlaylistTableRow: Identifiable {
    let entry: MusicLibrary.PlaylistEntry
    let songIndex: Int
    var id: String { entry.id }
}

struct MacPlaylistTableRows {
    let rows: [MacPlaylistTableRow]
    let songCount: Int
    let offsets: SongListScrollRowOffsets
}

/// 歌单表格分窗缓存：缓存键包含离线筛选状态与修订号、评分排序与修订号，确保全局离线模式或评分变更立即刷新可见行。
final class MacPlaylistTableRowsCache {
    struct Key: Equatable {
        let content: MusicLibrary.PlaylistContentVersion
        let playlistID: String
        let order: LibrarySongSortOrder?
        let playCountsVersion: UInt64
        let findText: String
        let effectiveOfflineOnly: Bool
        let offlineFilterRevision: UInt64
        let ratingSortOrder: MacSongRatingSortOrder?
        let reviewRevision: Int
    }

    private var key: Key?
    private var rows: MacPlaylistTableRows?

    func rows(for key: Key, make: () -> MacPlaylistTableRows) -> MacPlaylistTableRows {
        if key == self.key, let rows { return rows }
        let made = make()
        self.key = key
        rows = made
        return made
    }
}

/// 歌单表格一行里封面与各列的格子, 同歌曲页的 `MacSongTableRowContent`: 父视图每重算
/// 一次, 只有输入真变了的行重建。
struct MacPlaylistSongCells: View, Equatable {
    let song: Song
    let isEmphasized: Bool
    var enablesLinks = false
    let liked: Bool
    let plays: Int
    var rating: Int? = nil
    let artistName: String?
    let sourceName: String?
    let sourceDotColor: Color?
    let columns: [MacSongsColumn]
    let columnWidths: [MacSongsColumn: CGFloat]

    var body: some View {
        HStack(spacing: 12) {
            CachedArtworkView(
                coverRef: song.coverArtFileName, songID: song.id,
                size: 28, cornerRadius: 4,
                sourceID: song.sourceID, filePath: song.filePath,
                fileFormat: song.fileFormat
            )
            .frame(width: 32, alignment: .leading)

            ForEach(columns) { column in
                cell(column)
                    .frame(width: columnWidths[column] ?? 0, alignment: column.alignment)
            }
        }
    }

    @ViewBuilder
    private func cell(_ column: MacSongsColumn) -> some View {
        Group {
            switch column {
            case .title:
                HStack(spacing: 6) {
                    Text(song.title)
                        .font(.system(size: 12.5, weight: isEmphasized ? .semibold : .medium))
                        .foregroundStyle(isEmphasized ? PMColor.brand : PMColor.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if liked && !columns.contains(.liked) {
                        Image(systemName: LikeSymbolStyle.current.filled)
                            .font(.system(size: 10))
                            .foregroundStyle(PMColor.brand)
                    }
                }
            case .artist:
                MacSongTableArtistCell(song: song, displayName: artistName, enablesLinks: enablesLinks)
            case .album:
                MacSongTableAlbumCell(song: song, enablesLinks: enablesLinks)
            case .format:
                HStack(spacing: 6) {
                    PMFormatPill.forFormat(song.codecFormat.displayName)
                    if let sampleRate = song.formattedSampleRate {
                        Text(verbatim: sampleRate)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PMColor.textFaint)
                    }
                }
            case .liked:
                MacSongTableLikeButton(songID: song.id, isLiked: liked)
            case .duration:
                Text(song.duration.formattedDuration)
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textMuted)
            case .plays:
                playCountText(plays)
            case .sourcePlays:
                playCountText(song.serverPlayCount ?? 0)
            case .downloaded:
                MacSongTableDownloadIndicator(song: song)
            case .source:
                sourceCell
            case .year:
                Text(song.year.map(String.init) ?? "—")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PMColor.textMuted)
            case .rating:
                MacSongTableRatingCell(song: song, overrideRating: rating)
            case .dateAdded:
                Text(song.dateAdded, style: .date)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
            case .bitRate:
                Text(song.formattedBitRate ?? "—")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PMColor.textMuted)
            case .bitDepth:
                Text(song.formattedBitDepth ?? "—")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(PMColor.textMuted)
            }
        }
    }

    @ViewBuilder
    private func playCountText(_ plays: Int) -> some View {
        if plays > 0 {
            Text("\(plays)")
                .font(.system(size: 11.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textMuted)
        } else {
            Text(verbatim: "—")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PMColor.textFaint)
        }
    }

    private var sourceCell: some View {
        HStack(spacing: 5) {
            if let sourceName {
                Circle()
                    .fill(sourceDotColor ?? PMColor.textFaint)
                    .frame(width: 6, height: 6)
                Text(verbatim: sourceName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(verbatim: "—")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
            }
        }
    }
}
#endif
