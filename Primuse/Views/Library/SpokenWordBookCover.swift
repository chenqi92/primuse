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
    /// 仅封面书架自己绘制缺图封面。保留缓存和内嵌图加载，即使没有封面引用。
    var onShelfArtworkResolution: ((Bool) -> Void)? = nil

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
            showsPlaceholder: onShelfArtworkResolution == nil,
            fillsProposedSize: true,
            onResolutionChange: onShelfArtworkResolution ?? { _ in }
        )
        .bookCoverLayout(frameAspectRatio: SpokenWordCoverLayout.aspectRatio)
    }
}

/// One book on the shelf: a book-shaped cover with its progress underneath, a
/// check when it has been heard to the end.
struct SpokenWordBookCoverCell: View {
    let book: SpokenWordBook
    let coverSong: Song?
    let isPlaying: Bool
    let tint: Color
    /// 书架模式在封面下显示书名和副标题。
    var showsText = true
    @State private var missingArtworkSongID: String?

    @ViewBuilder private var cover: some View {
        if showsText {
            SpokenWordBookCover(song: coverSong)
        } else if let coverSong {
            SpokenWordBookCover(song: coverSong) { resolved in
                missingArtworkSongID = resolved ? nil : coverSong.id
            }
            .background {
                if missingArtworkSongID == coverSong.id { titleCover }
            }
        } else {
            Color.clear
                .aspectRatio(SpokenWordCoverLayout.aspectRatio, contentMode: .fit)
                .overlay { titleCover }
        }
    }

    private var titleCover: some View {
        SpokenWordShelfTitleCover(info: SpokenWordBookPresentationResolver.shelfHeader(for: book, coverSong: coverSong))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityHidden(true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            cover
                .overlay(alignment: .topLeading) {
                    if book.isFinished {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, tint)
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                            .padding(6)
                            .accessibilityLabel(Text("spoken_word_finished"))
                    }
                }
                .overlay {
                    // 正在放的书留在书架原位,封面压暗并写上「正在播放」(#418)。
                    if isPlaying {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(.black.opacity(0.5))
                            VStack(spacing: 4) {
                                Image(systemName: "waveform")
                                    .font(.title3.weight(.semibold))
                                Text("now_playing")
                                    .font(.caption2.weight(.semibold))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.8)
                            }
                            .foregroundStyle(.white)
                            .padding(6)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .mediaZoomSource(.spokenWordBook, id: book.id, shape: .roundedRect(10))

            // Always laid out so covers line up whether a book is started or
            // not; only drawn once there is progress to show.
            SpokenWordProgressBar(value: book.fractionComplete, tint: tint)
                .opacity(book.lastListenedAt != nil && !book.isFinished ? 1 : 0)
                .accessibilityHidden(book.lastListenedAt == nil || book.isFinished)

            if showsText {
                let info = SpokenWordBookPresentationResolver.shelfHeader(for: book, coverSong: coverSong)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: info.displayTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isPlaying ? tint : .primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(SpokenWordBookSupport.subtitle(book, authorOverride: info.creditLine))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .modifier(SpokenWordCoverOnlyAccessibility(book: book, isActive: !showsText))
    }
}

private struct SpokenWordShelfTitleCover: View {
    let info: SpokenWordBookHeaderPresentation

    private var ink: Color {
        let hue = info.displayTitle.utf8.reduce(0) { ($0 * 31 + Int($1)) % 360 }
        return Color(hue: Double(hue) / 360, saturation: 0.52, brightness: 0.43)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: info.displayTitle)
                .font(.system(.subheadline, design: .serif, weight: .semibold))
                .lineLimit(3)
                .minimumScaleFactor(0.75)
                .layoutPriority(1)
            if let credit = info.creditLine {
                Text(verbatim: credit)
                    .font(.caption2)
                    .opacity(0.85)
                    .lineLimit(1)
            }
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .padding(.top, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(ink.gradient)
    }
}

/// 仅封面书架始终朗读书名，副标题与「已听完」放进值里。
private struct SpokenWordCoverOnlyAccessibility: ViewModifier {
    let book: SpokenWordBook
    let isActive: Bool

    func body(content: Content) -> some View {
        if isActive {
            content
                .accessibilityLabel(Text(verbatim: SpokenWordBookSupport.title(of: book)))
                .accessibilityValue(Text(verbatim: value))
        } else {
            content
        }
    }

    private var value: String {
        let subtitle = SpokenWordBookSupport.subtitle(book)
        guard book.isFinished else { return subtitle }
        return [subtitle, String(localized: "spoken_word_finished")]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}
