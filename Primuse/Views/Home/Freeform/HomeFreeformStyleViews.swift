#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 9 种区域展示方案的微型示意图(不堆砌说明文字,由图形本身直观传达排布形态)。
struct HomeFreeformStyleSchematic: View {
    let style: HomeFreeformDisplayStyle
    var isSelected: Bool = false

    private var fill: Color {
        isSelected ? Color.accentColor : Color.primary.opacity(0.28)
    }

    private var secondaryFill: Color {
        isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.14)
    }

    var body: some View {
        ZStack {
            switch style {
            case .colorBlocks:
                VStack(spacing: 3) {
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(fill)
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(secondaryFill)
                    }
                    HStack(spacing: 3) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(secondaryFill)
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(fill.opacity(0.75))
                    }
                }

            case .compactCards:
                VStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { _ in
                        HStack(spacing: 3) {
                            miniPillCard
                            miniPillCard
                        }
                    }
                }

            case .verticalList:
                VStack(spacing: 3.5) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(fill)
                                .frame(width: 9, height: 9)
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(secondaryFill)
                                .frame(height: 5)
                        }
                    }
                }

            case .horizontalList:
                HStack(spacing: 4) {
                    ForEach(0..<2, id: \.self) { col in
                        VStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { _ in
                                HStack(spacing: 2.5) {
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(col == 0 ? fill : secondaryFill)
                                        .frame(width: 7, height: 7)
                                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                        .fill(secondaryFill)
                                        .frame(height: 4)
                                }
                            }
                        }
                    }
                }

            case .coverCarousel:
                HStack(spacing: 3.5) {
                    ForEach(0..<3, id: \.self) { idx in
                        VStack(alignment: .leading, spacing: 2) {
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .fill(idx == 0 ? fill : secondaryFill)
                                .aspectRatio(1, contentMode: .fit)
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(secondaryFill)
                                .frame(height: 2.5)
                        }
                    }
                }

            case .coverGrid:
                VStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { col in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill((row + col).isMultiple(of: 2) ? fill : secondaryFill)
                            }
                        }
                    }
                }

            case .heroBanner:
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [fill, secondaryFill],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white.opacity(0.85))
                            .frame(width: 13, height: 13)
                        VStack(alignment: .leading, spacing: 2) {
                            Capsule().fill(Color.white.opacity(0.85)).frame(width: 18, height: 3)
                            Capsule().fill(Color.white.opacity(0.55)).frame(width: 11, height: 2.5)
                        }
                    }
                    .padding(4)
                }

            case .collageCard:
                HStack(spacing: 4) {
                    VStack(spacing: 2) {
                        HStack(spacing: 2) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(fill)
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(secondaryFill)
                        }
                        HStack(spacing: 2) {
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(secondaryFill)
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(fill.opacity(0.75))
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)
                    VStack(alignment: .leading, spacing: 3) {
                        Capsule().fill(fill).frame(height: 4)
                        Capsule().fill(secondaryFill).frame(width: 14, height: 3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(3)
                .background(secondaryFill.opacity(0.35), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            case .artistCards:
                HomeArtistCardsSchematic(strong: fill, soft: secondaryFill)
            }
        }
        .frame(width: 52, height: 34)
        .accessibilityHidden(true)
    }

    private var miniPillCard: some View {
        HStack(spacing: 2.5) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(fill)
                .frame(width: 8, height: 8)
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(secondaryFill)
                .frame(height: 4)
        }
        .padding(2)
        .background(secondaryFill.opacity(0.35), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
    }
}

/// 自由区块条目的统一封面缩略图(支持单图、四宫格拼贴、电台台标、远程播客图与色调符号兜底)。
struct HomeFreeformArtworkThumb: View {
    let item: HomeFreeformCardItem
    var size: CGFloat
    var cornerRadius: CGFloat = 10
    var prefersCollage: Bool = false
    var fillsProposedSize: Bool = false

    private var resolvedTint: Color {
        Color(freeformHex: item.tintHex) ?? Color.accentColor
    }

    var body: some View {
        Group {
            if case .radio(let station) = item.payload {
                RadioStationArtworkView(station: station, size: size, cornerRadius: cornerRadius)
            } else if case .artist(let artist) = item.payload {
                artistArtwork(artist)
            } else if case .playlist(let playlist, _) = item.payload {
                playlistEntryArtwork(.playlist(playlist))
            } else if case .smartPlaylist(let smart, _) = item.payload {
                playlistEntryArtwork(.smart(smart))
            } else if prefersCollage, item.coverSongs.count >= 4 {
                collageGrid
            } else if let first = item.coverSongs.first {
                CachedArtworkView(
                    coverRef: first.coverArtFileName,
                    songID: first.id,
                    size: size,
                    cornerRadius: fillsProposedSize ? 0 : cornerRadius,
                    sourceID: first.sourceID,
                    filePath: first.filePath,
                    fileFormat: first.fileFormat,
                    fillsProposedSize: fillsProposedSize
                )
            } else if let remoteURL = item.remoteArtworkURL {
                CachedArtworkView(
                    coverRef: remoteURL.absoluteString,
                    songID: nil,
                    size: size,
                    cornerRadius: fillsProposedSize ? 0 : cornerRadius,
                    sourceID: "freeform.remote",
                    fillsProposedSize: fillsProposedSize
                )
            } else {
                symbolFallback
            }
        }
        .frame(
            width: fillsProposedSize ? nil : size,
            height: fillsProposedSize ? nil : size
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        }
    }

    @ViewBuilder
    private func playlistEntryArtwork(_ entry: HomePlaylistEntry) -> some View {
        if fillsProposedSize {
            GeometryReader { proxy in
                let side = max(1, min(proxy.size.width, proxy.size.height))
                HomePlaylistEntryArtwork(entry: entry, size: side, cornerRadius: 0)
            }
        } else {
            HomePlaylistEntryArtwork(entry: entry, size: size, cornerRadius: cornerRadius)
        }
    }

    private var collageGrid: some View {
        let songs = Array(item.coverSongs.prefix(4))
        let half = max(24, size * 0.5)
        return GeometryReader { geo in
            let cellW = max(12, (geo.size.width - 2) * 0.5)
            let cellH = max(12, (geo.size.height - 2) * 0.5)
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    collageCell(songs[0], width: cellW, height: cellH, decode: half)
                    collageCell(songs[1], width: cellW, height: cellH, decode: half)
                }
                HStack(spacing: 2) {
                    collageCell(songs[2], width: cellW, height: cellH, decode: half)
                    collageCell(songs[3], width: cellW, height: cellH, decode: half)
                }
            }
        }
        .background(resolvedTint.opacity(0.14))
    }

    private func collageCell(_ song: Song, width: CGFloat, height: CGFloat, decode: CGFloat) -> some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: decode,
            cornerRadius: 0,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            fillsProposedSize: true
        )
        .frame(width: width, height: height)
        .clipped()
    }

    private var symbolFallback: some View {
        ZStack {
            LinearGradient(
                colors: [resolvedTint.opacity(0.30), resolvedTint.opacity(0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: item.symbolName)
                .font(.system(size: max(16, min(34, size * 0.36)), weight: .semibold))
                .foregroundStyle(resolvedTint)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 将解析好的区块(`HomeFreeformResolvedBlock`)按用户指定的 9 种展示方案渲染出来。
struct HomeFreeformSectionStyleRenderer: View {
    let block: HomeFreeformBlock
    let resolved: HomeFreeformResolvedBlock
    var usesWideMetrics: Bool = false
    var isCompactHeight: Bool = false
    /// 封面网格、块状、小卡片按哪种画布分列(`HomeGridPolicy`)。
    var gridCanvas: HomeGridCanvas = .narrow
    var horizontalInset: CGFloat = 20
    var cardSurface: Color
    var currentPlayingSongID: String?
    var onActivateItem: (HomeFreeformCardItem) -> Void
    var onPlayItem: (HomeFreeformCardItem, Bool) -> Void
    var onOpenDetailItem: (HomeFreeformCardItem) -> Void
    var onPlayBlock: (Bool) -> Void
    var onResumeItem: ((HomeFreeformCardItem) -> Void)? = nil

    private var blockTint: Color {
        Color(freeformHex: resolved.tintHex ?? block.tintHex) ?? Color.accentColor
    }

    var body: some View {
        switch block.displayStyle {
        case .colorBlocks:
            colorBlocksView
        case .compactCards:
            compactCardsView
        case .verticalList:
            verticalListView
        case .horizontalList:
            horizontalListView
        case .coverCarousel:
            coverCarouselView
        case .coverGrid:
            coverGridView
        case .heroBanner:
            heroBannerView
        case .collageCard:
            collageCardView
        case .artistCards:
            artistCardsView
        }
    }

    /// 三种网格的列:手机竖着拿照用户选的列数排,更宽的画布按这一块真正拿到的宽度分列。
    private var gridColumns: [GridItem] {
        HomeGridPolicy.tracks(for: block.displayStyle, columns: block.columnCount, on: gridCanvas)?.gridItems() ?? []
    }

    // MARK: - 1. 块状 (Color Blocks)

    private var colorBlocksView: some View {
        // Mac 首页是懒加载列表,这几种样式嵌在里面,格子都走 `LazyItemCell`。
        LazyVGrid(columns: gridColumns, spacing: 10) {
            ForEach(Array(resolved.items.enumerated()), id: \.element.id) { @Sendable index, item in LazyItemCell {
                PMScrollingButton {
                    onActivateItem(item)
                } label: {
                    colorBlockTile(item, paletteIndex: index)
                }
                .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
            } }
        }
        .padding(.horizontal, horizontalInset)
    }

    private static let fallbackBlockHexes = [
        "D95D39", "2D7DD2", "3D8B6E", "8F5CF6", "C97A3E", "E05368", "0096C7", "5B6C8F"
    ]

    private func colorBlockTile(_ item: HomeFreeformCardItem, paletteIndex: Int) -> some View {
        let hex = item.tintHex ?? resolved.tintHex ?? Self.fallbackBlockHexes[paletteIndex % Self.fallbackBlockHexes.count]
        let baseColor = Color(freeformHex: hex) ?? blockTint
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [baseColor.opacity(0.92), baseColor.opacity(0.68)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            // 右下角微倾封面或符号徽章(无 GeometryReader 开销,兼容 RTL)
            Group {
                if hasArtworkThumb(item) {
                    HomeFreeformArtworkThumb(
                        item: item,
                        size: 56,
                        cornerRadius: 10,
                        prefersCollage: item.coverSongs.count >= 4
                    )
                    .rotationEffect(.degrees(11))
                    .shadow(color: .black.opacity(0.22), radius: 6, y: 3)
                    .offset(x: 6, y: 8)
                } else {
                    Image(systemName: item.symbolName)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white.opacity(0.22))
                        .offset(x: -6, y: -4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)

            VStack(alignment: .leading, spacing: 5) {
                Text(item.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if let badge = item.badge ?? (item.subtitle.isEmpty ? nil : item.subtitle) {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 12)
            .padding(.trailing, 34)
        }
        .frame(height: 88)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.6)
        }
    }

    // MARK: - 2. 小卡片 (Compact Cards)

    private var compactCardsView: some View {
        LazyVGrid(columns: gridColumns, spacing: 8) {
            ForEach(resolved.items) { @Sendable item in LazyItemCell {
                PMScrollingButton {
                    onActivateItem(item)
                } label: {
                    compactCardTile(item)
                }
                .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
            } }
        }
        .padding(.horizontal, horizontalInset)
    }

    private func compactCardTile(_ item: HomeFreeformCardItem) -> some View {
        let isPlaying = isItemPlaying(item)
        return HStack(spacing: 10) {
            HomeFreeformArtworkThumb(
                item: item,
                size: 46,
                cornerRadius: 9,
                prefersCollage: item.coverSongs.count >= 4
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .frame(height: 56)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 3. 列表 (Vertical List)

    private var verticalListView: some View {
        VStack(spacing: 0) {
            ForEach(Array(resolved.items.enumerated()), id: \.element.id) { index, item in
                PMScrollingButton {
                    onActivateItem(item)
                } label: {
                    verticalListRow(item)
                }
                .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")

                if index < resolved.items.count - 1 {
                    Divider().padding(.leading, 62)
                }
            }
        }
        .padding(.horizontal, horizontalInset)
    }

    private func verticalListRow(_ item: HomeFreeformCardItem) -> some View {
        let isPlaying = isItemPlaying(item)
        return HStack(spacing: 12) {
            HomeFreeformArtworkThumb(
                item: item,
                size: 48,
                cornerRadius: 9,
                prefersCollage: item.coverSongs.count >= 4
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if isPlaying {
                SongRowPlayingWaveform(font: .caption.weight(.semibold))
            } else if isSongPayload(item) {
                Image(systemName: "play.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            } else {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    // MARK: - 4. 横向列表 (Horizontal List)

    private var horizontalListView: some View {
        let configuredRows = isCompactHeight ? min(block.rowCount, 2) : block.rowCount
        let rowCount = max(1, min(configuredRows, max(1, resolved.items.count)))
        let tileWidth: CGFloat = usesWideMetrics ? 304 : 256
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(
                rows: Array(repeating: GridItem(.fixed(58), spacing: 8, alignment: .top), count: rowCount),
                spacing: 10
            ) {
                ForEach(resolved.items) { @Sendable item in LazyItemCell {
                    PMScrollingButton {
                        onActivateItem(item)
                    } label: {
                        horizontalListRowTile(item)
                            .frame(width: tileWidth, height: 58)
                    }
                    .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
                } }
            }
            .padding(.horizontal, horizontalInset)
        }
    }

    private func horizontalListRowTile(_ item: HomeFreeformCardItem) -> some View {
        let isPlaying = isItemPlaying(item)
        return HStack(spacing: 10) {
            HomeFreeformArtworkThumb(
                item: item,
                size: 46,
                cornerRadius: 8,
                prefersCollage: item.coverSongs.count >= 4
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 6)
        .frame(maxHeight: .infinity)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 5. 横向封面 (Cover Carousel)

    private var coverCarouselView: some View {
        let cardWidth = carouselCardWidth
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(rows: carouselRows, spacing: 14) {
                ForEach(resolved.items) { @Sendable item in LazyItemCell {
                    PMScrollingButton {
                        onActivateItem(item)
                    } label: {
                        squareCoverCard(item, width: cardWidth)
                    }
                    .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
                } }
            }
            .padding(.horizontal, horizontalInset)
        }
    }

    func squareCoverCard(_ item: HomeFreeformCardItem, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HomeFreeformArtworkThumb(
                item: item,
                size: width,
                cornerRadius: 12,
                prefersCollage: item.coverSongs.count >= 4
            )
            Text(item.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(item.subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: - 6. 封面网格 (Cover Grid)

    private var coverGridView: some View {
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 16) {
            ForEach(resolved.items) { @Sendable item in LazyItemCell {
                PMScrollingButton {
                    onActivateItem(item)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Color.clear
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                HomeFreeformArtworkThumb(
                                    item: item,
                                    size: 240,
                                    cornerRadius: 12,
                                    prefersCollage: item.coverSongs.count >= 4,
                                    fillsProposedSize: true
                                )
                            }
                        Text(item.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(item.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
            } }
        }
        .padding(.horizontal, horizontalInset)
    }

    // MARK: - 7. 焦点大卡 (Hero Banner)

    @ViewBuilder
    private var heroBannerView: some View {
        let items = resolved.items
        if items.count <= 1, let single = items.first {
            heroBannerCard(single)
                .padding(.horizontal, horizontalInset)
        } else {
            let bannerWidth: CGFloat = usesWideMetrics ? 380 : 318
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(items) { @Sendable item in LazyItemCell {
                        heroBannerCard(item)
                            .frame(width: bannerWidth)
                    } }
                }
                .padding(.horizontal, horizontalInset)
            }
        }
    }

    private func heroBannerCard(_ item: HomeFreeformCardItem) -> some View {
        let tint = Color(freeformHex: item.tintHex ?? resolved.tintHex) ?? blockTint
        let artSize: CGFloat = block.coverSize == .small ? 84 : 104
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [tint.opacity(0.28), cardSurface, tint.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            HStack(spacing: 16) {
                PMScrollingButton {
                    onActivateItem(item)
                } label: {
                    HomeFreeformArtworkThumb(
                        item: item,
                        size: artSize,
                        cornerRadius: 14,
                        prefersCollage: item.coverSongs.count >= 4
                    )
                    .shadow(color: .black.opacity(0.16), radius: 8, y: 4)
                }

                VStack(alignment: .leading, spacing: 6) {
                    PMScrollingButton {
                        onActivateItem(item)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if !item.subtitle.isEmpty {
                                Text(item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 8) {
                        Button {
                            onPlayItem(item, false)
                        } label: {
                            Label(String(localized: "play"), systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(tint)
                        .clipShape(Capsule())

                        if !isRadioOrPodcast(item) {
                            Button {
                                onPlayItem(item, true)
                            } label: {
                                Image(systemName: "shuffle")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                            .clipShape(Capsule())
                            .accessibilityLabel(Text("shuffle"))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(tint.opacity(0.24), lineWidth: 0.75)
        }
        .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
    }

    // MARK: - 8. 封面拼贴 (Collage Card)

    @ViewBuilder
    private var collageCardView: some View {
        let items = resolved.items
        if items.count <= 1 || usesSingleSummaryCollage {
            singleBlockCollageCard
                .padding(.horizontal, horizontalInset)
        } else {
            let cardWidth: CGFloat = block.coverSize == .small ? 186 : 220
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(items) { @Sendable item in LazyItemCell {
                        itemCollageTile(item, width: cardWidth)
                    } }
                }
                .padding(.horizontal, horizontalInset)
            }
        }
    }

    private var usesSingleSummaryCollage: Bool {
        switch block.source {
        case .customRule(_, let g, _), .genre(_, _, let g), .tagValue(_, _, let g),
             .smartPlaylist(_, _, let g), .folder(_, _, let g), .artist(_, _, let g):
            return g == .summaryCard
        default:
            return false
        }
    }

    /// 把整个区块前 4 首代表封面拼成一张四宫格精选卡。
    private var singleBlockCollageCard: some View {
        let representativeSongs: [Song] = {
            var collected: [Song] = []
            for item in resolved.items {
                for s in item.coverSongs where !collected.contains(where: { $0.id == s.id }) {
                    collected.append(s)
                    if collected.count >= 4 { return collected }
                }
            }
            return collected
        }()
        let singleItem = !usesSingleSummaryCollage && resolved.items.count == 1 ? resolved.items.first : nil
        let fallbackSubtitle = resolved.headerSubtitle.isEmpty
            ? LibraryCountText.songs(resolved.totalCount)
            : resolved.headerSubtitle
        let synthetic = HomeFreeformCardItem(
            id: singleItem?.id ?? "collage:\(block.id)",
            title: singleItem?.title ?? resolved.headerTitle,
            subtitle: singleItem?.subtitle ?? fallbackSubtitle,
            badge: singleItem?.badge ?? LibraryCountText.songs(resolved.totalCount),
            tintHex: singleItem?.tintHex ?? resolved.tintHex ?? block.tintHex,
            symbolName: singleItem?.symbolName ?? resolved.iconName,
            coverSongs: representativeSongs,
            payload: resolved.items.first?.payload ?? .slice(.blockAll(block), songIDs: resolved.playableSongIDs)
        )
        let mosaicSize: CGFloat = block.coverSize == .small ? 96 : 118
        return HStack(spacing: 14) {
            PMScrollingButton {
                onActivateItem(synthetic)
            } label: {
                HomeFreeformArtworkThumb(
                    item: synthetic,
                    size: mosaicSize,
                    cornerRadius: 14,
                    prefersCollage: true
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                PMScrollingButton {
                    onActivateItem(synthetic)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(synthetic.title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(synthetic.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if !resolved.playableSongIDs.isEmpty {
                    HStack(spacing: 8) {
                        Button {
                            onPlayBlock(false)
                        } label: {
                            Label(String(localized: "play"), systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(blockTint)
                        .clipShape(Capsule())

                        Button {
                            onPlayBlock(true)
                        } label: {
                            Image(systemName: "shuffle")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .clipShape(Capsule())
                        .accessibilityLabel(Text("shuffle"))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(blockTint.opacity(0.20), lineWidth: 0.7)
        }
    }

    private func itemCollageTile(_ item: HomeFreeformCardItem, width: CGFloat) -> some View {
        PMScrollingButton {
            onActivateItem(item)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HomeFreeformArtworkThumb(
                    item: item,
                    size: width,
                    cornerRadius: 14,
                    prefersCollage: true
                )
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(item.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
            }
            .frame(width: width, alignment: .leading)
        }
        .contextMenu { itemContextMenu(item) }
                .accessibilityIdentifier("home.freeform.item.\(item.id)")
    }

    // MARK: - Menus & Helpers

    @ViewBuilder
    func itemContextMenu(_ item: HomeFreeformCardItem) -> some View {
        if let onResumeItem, HomeFreeformPlaybackCoordinator.hasSavedResumePoint(for: item) {
            Button { onResumeItem(item) } label: {
                Label(String(localized: "playlist_resume_continue"), systemImage: "play.circle.fill")
            }
        }
        Button {
            onPlayItem(item, false)
        } label: {
            Label(String(localized: "play"), systemImage: "play.fill")
        }
        if !isRadioOrPodcast(item) {
            Button {
                onPlayItem(item, true)
            } label: {
                Label(String(localized: "shuffle"), systemImage: "shuffle")
            }
        }
        if !isSongPayload(item) {
            Button {
                onOpenDetailItem(item)
            } label: {
                Label(HomeFreeformText.string("home_freeform_open_detail"), systemImage: "arrow.up.right.square")
            }
        }
    }

    private func isItemPlaying(_ item: HomeFreeformCardItem) -> Bool {
        guard let currentPlayingSongID else { return false }
        if case .song(let song) = item.payload {
            return song.id == currentPlayingSongID
        }
        return false
    }

    private func isSongPayload(_ item: HomeFreeformCardItem) -> Bool {
        if case .song = item.payload { return true }
        return false
    }

    private func isRadioOrPodcast(_ item: HomeFreeformCardItem) -> Bool {
        switch item.payload {
        case .radio, .podcastShow, .libraryPodcastShow: true
        default: false
        }
    }

    private func hasArtworkThumb(_ item: HomeFreeformCardItem) -> Bool {
        if !item.coverSongs.isEmpty || item.remoteArtworkURL != nil { return true }
        switch item.payload {
        case .artist, .playlist, .smartPlaylist, .radio: return true
        default: return false
        }
    }
}
#endif
