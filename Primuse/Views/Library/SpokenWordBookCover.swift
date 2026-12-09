import PrimuseKit
import SwiftUI

/// A book's cover, the first item's artwork, in a square frame
/// (`SpokenWordCoverLayout`) with the artwork fitted whole inside it, never
/// cropped or stretched. Where a portrait or wide cover leaves room, a blurred
/// enlargement of the same art fills it.
/// Shared by the shelf, the book page and the home cards.
struct SpokenWordBookCover: View {
    let song: Song?
    /// Fixed width, height following the book shape; nil takes the width
    /// the container offers (a grid cell).
    var width: CGFloat? = nil
    var cornerRadius: CGFloat = 10
    /// Decode bucket; defaults to the frame's longer side for a fixed width,
    /// and to the measured cell width on the shelf grid.
    var decodeSize: CGFloat? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if let song, PodcastPlaybackSong.isEpisode(song) || SpokenWordStore.shared.isPodcast(song), let width {
            // 播客单集(订阅的,或本机下载的)不是书:封面是方的,边长取书框的高,占的还是同一块槽位。
            let side = SpokenWordCoverLayout.height(forWidth: width)
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: decodeSize ?? side,
                cornerRadius: 0,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                placeholderIcon: "antenna.radiowaves.left.and.right",
                fillsProposedSize: true
            )
            .frame(width: side, height: side)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
        } else {
            bookFrame(shape)
        }
    }

    private func bookFrame(_ shape: RoundedRectangle) -> some View {
        Color.clear
            .aspectRatio(SpokenWordCoverLayout.aspectRatio, contentMode: .fit)
            .if(width != nil) { view in
                view.frame(width: width!, height: SpokenWordCoverLayout.height(forWidth: width!))
            }
            .overlay {
                if let size = decodeSize ?? width.map({ SpokenWordCoverLayout.height(forWidth: $0) }) {
                    artwork(size: size)
                } else {
                    // 书架格子的宽度由网格决定:按实际格宽解码。解码按短边取档,
                    // 写死一个大尺寸会让每张封面占好几倍内存,共享缓存装不下几本书,
                    // 滚回来、换个页面再回来就只能重新读盘、回源,封面一遍遍重新加载。
                    GeometryReader { proxy in
                        artwork(size: proxy.size.width > 0 ? proxy.size.width : 200)
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
    }

    private func artwork(size: CGFloat) -> some View {
        CachedArtworkView(
            coverRef: SpokenWordBookIntroLoader.effectiveCoverReference(for: song),
            songID: song?.id,
            size: size,
            cornerRadius: 0,
            sourceID: song?.sourceID,
            filePath: song?.filePath,
            fileFormat: song?.fileFormat,
            placeholderIcon: "book.closed",
            fillsProposedSize: true
        )
        .bookCoverLayout(frameAspectRatio: SpokenWordCoverLayout.aspectRatio)
    }
}
