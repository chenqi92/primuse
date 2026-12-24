#if os(tvOS)
import SwiftUI
import UIKit
import PrimuseKit

/// 歌单的封面墙：这张歌单里各张专辑的封面斜着排满，一格一张。封面少时格子大一些，凑不满的格子画取色块，
/// 不到 4 张拼不成墙时铺 `fallback` 那一张大图（`PlaylistCoverWallPolicy`）。上次听到那首的专辑亮一圈。
/// 只是背景：不接焦点，读屏跳过。
struct TVPlaylistCoverWall<Fallback: View>: View {
    let covers: [PlaylistWallCover]
    let size: CGSize
    /// 封面够多时一行几格。
    let columns: Int
    let tint: Color
    let tint2: Color
    /// `covers` 的第一张是上次听到那首的专辑时，墙上这个位置（按行列的比例）那一格放它并亮起来。
    var highlight: UnitPoint? = nil
    @ViewBuilder let fallback: () -> Fallback

    private static var angle: Double { -9 }

    var body: some View {
        Group {
            switch PlaylistCoverWallPolicy.layout(coverCount: covers.count, columns: columns) {
            case .single:
                fallback()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            case .wall(let columns):
                wall(columns: columns)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func wall(columns: Int) -> some View {
        // 转过 9 度的墙要比画框宽一圈、高一截，四个角才铺得满。
        let spread = max(1, size.width * 1.3)
        let gap = spread / CGFloat(columns) * 0.06
        let tile = (spread - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let rows = max(1, Int((size.height * 1.5 / (tile + gap)).rounded(.up)))
        let lit = highlight.map { point in
            min(rows - 1, Int(CGFloat(rows) * point.y)) * columns + min(columns - 1, Int(CGFloat(columns) * point.x))
        }
        let assignment = PlaylistCoverWallPolicy.tiles(count: rows * columns, columns: columns,
                                                       covers: covers.count, highlight: lit)
        return VStack(spacing: gap) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: gap) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        cell(assignment[index], tile: tile, lit: index == lit)
                    }
                }
            }
        }
        .fixedSize()
        .rotationEffect(.degrees(Self.angle))
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    @ViewBuilder
    private func cell(_ cover: Int?, tile: CGFloat, lit: Bool) -> some View {
        let radius = tile * 0.05
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if let cover, covers.indices.contains(cover) {
            TVPlaylistCoverTile(cover: covers[cover], side: tile, radius: radius, tint: tint, tint2: tint2)
                .overlay {
                    if lit { shape.strokeBorder(tint.tvLifted(0.55), lineWidth: max(3, tile * 0.025)) }
                }
                .shadow(color: lit ? tint.tvLifted(0.3).opacity(0.75) : .clear, radius: lit ? tile * 0.14 : 0)
                .zIndex(lit ? 1 : 0)
        } else {
            TVPlaylistTintTile(side: tile, radius: radius, tint: tint, tint2: tint2)
        }
    }
}

/// 墙上、海报上的一格封面：图解出来之前（或这张专辑没有封面）先是一块取色，不画占位的音符，
/// 不然没封面的专辑一多，墙上全是灰底音符。
struct TVPlaylistCoverTile: View {
    let cover: PlaylistWallCover
    let side: CGFloat
    let radius: CGFloat
    let tint: Color
    let tint2: Color
    @State private var resolved = false

    var body: some View {
        ZStack {
            TVPlaylistTintTile(side: side, radius: radius, tint: tint, tint2: tint2)
            TVArtworkView(coverKey: cover.albumID.isEmpty ? cover.id : cover.albumID, artist: cover.artist,
                          album: cover.album, songID: cover.songID, coverRef: cover.coverReference,
                          tint: tint, tint2: tint2, glyph: TVLibraryTint.glyph(cover.album),
                          size: side, radius: radius, maxSampleSide: 320,
                          onResolutionChange: { value in if resolved != value { resolved = value } })
                .opacity(resolved ? 1 : 0)
                .animation(.easeOut(duration: 0.3), value: resolved)
        }
        .frame(width: side, height: side)
    }
}

/// 一块取色：墙上凑不满的格子、还没有封面的格子。
struct TVPlaylistTintTile: View {
    let side: CGFloat
    let radius: CGFloat
    let tint: Color
    let tint2: Color

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(LinearGradient(colors: [tint.opacity(0.42), tint2.opacity(0.55)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: side, height: side)
    }
}

/// 海报上的封面方块：四张不同专辑的封面拼成 2×2。自己选过或上传过封面、服务端给了封面、凑不满四张专辑时
/// 就是那一张（`TVPlaylistArtworkView`）；「我喜欢」、星级这类一首都没有时画取色字形（`TVPlaylistPoster`）。
struct TVPlaylistMosaic: View {
    @Environment(TVStore.self) private var store
    @TVDrawnPlaylist var playlist: TVPlaylist
    let side: CGFloat

    var body: some View {
        let quad = quadSongs
        if quad.count == 4 {
            let half = side / 2
            let (tint, tint2) = store.playlistTints(playlist)
            VStack(spacing: 0) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(0..<2, id: \.self) { column in
                            TVPlaylistCoverTile(cover: quad[row * 2 + column], side: half, radius: 0, tint: tint, tint2: tint2)
                        }
                    }
                }
            }
            .frame(width: side, height: side)
            .accessibilityHidden(true)
        } else if playlist.drawsGlyphArtwork && playlist.artworkCandidates.isEmpty {
            TVPlaylistPoster(playlist: playlist, width: side, height: side)
        } else {
            TVPlaylistArtworkView(playlist: playlist, size: side, height: side)
                .accessibilityHidden(true)
        }
    }

    /// 自动封面时取前四张不同专辑的封面；选过封面、服务端给了封面就不拼。
    private var quadSongs: [PlaylistWallCover] {
        guard case .automatic = store.library.artworkPresentation(
            for: LibraryArtworkOwner(kind: .playlist, id: playlist.id)
        ).resolution, !playlist.artworkCandidates.contains(where: { $0.kind == .dedicated }) else { return [] }
        var seen = Set<String>()
        var result: [PlaylistWallCover] = []
        for candidate in playlist.artworkCandidates where candidate.kind == .song {
            guard let song = store.library.visibleSong(id: candidate.songID) else { continue }
            let cover = PlaylistWallCover(song: song)
            guard seen.insert(cover.id).inserted else { continue }
            result.append(cover)
            if result.count == 4 { break }
        }
        return result
    }
}

extension Color {
    /// 往白里调：压在暗底上的取色字和描边亮一点才看得清。`amount` 0 不变，1 是白。
    func tvLifted(_ amount: CGFloat) -> Color {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return self }
        let t = min(1, max(0, amount))
        return Color(.sRGB, red: red + (1 - red) * t, green: green + (1 - green) * t,
                     blue: blue + (1 - blue) * t, opacity: alpha)
    }

    /// 这个底色上用深色字（亮黄、浅橙这类底配白字看不清）。
    var tvPrefersDarkText: Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return false }
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue > 0.62
    }
}
#endif
