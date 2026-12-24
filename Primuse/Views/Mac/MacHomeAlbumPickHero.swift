#if os(macOS)
import SwiftUI
import PrimuseKit

/// 首页主卡的尺寸。叙事版与情景推荐版共用一个高度。
enum MacHomeHeroMetrics {
    static let height: CGFloat = 296
}

/// 首页主卡的外壳:暖色氛围背板 + 单焦点主内容。「接着听」已独立移到主卡下方区块。
struct MacHomeHeroCard<Base: View, Content: View>: View {
    /// 最底下那层底色。叙事版把它做成整张卡的点击区。
    @ViewBuilder let base: Base
    @ViewBuilder let content: Content

    /// 主内容区的高度: 卡高减去上下留白。
    private static var contentHeight: CGFloat { MacHomeHeroMetrics.height - 2 * PMSpace.l24 }

    var body: some View {
        content
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.contentHeight)
            .padding(.horizontal, PMSpace.xxl)
            .padding(.vertical, PMSpace.l24)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    base
                    // Hero 的 ambient 用固定 brand 暖色, 不跟 theme.accentColor 走。
                    // AmbientBackdrop 内部用 blur + offset 把色圈推到卡外, 不靠内部 clipShape
                    // (drawingGroup 栅格化会让 clip 失效), 在最外层统一裁剪。
                    AmbientBackdrop(
                        accent: PMColor.brand,
                        darkAccent: PMColor.brand.opacity(0.55),
                        strength: 0.72
                    )
                    // 色斑是 720 见方的固定圆, 不让它把主卡撑到 720 宽: 窄窗口下主卡会越出右边。
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .allowsHitTesting(false)
                }
            }
            // 整张卡裁到圆角矩形 —— 色圈的 blur 会越界, 不切的话暖色会漏到卡的上下方。
            .clipShape(RoundedRectangle(cornerRadius: PMRadius.xxl, style: .continuous))
            // 边框 + 收紧的浮动阴影 (半径小, 免得阴影把卡边的暖色又扩散回外面)。
            .overlay {
                RoundedRectangle(cornerRadius: PMRadius.xxl, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.45), radius: 8, y: 4)
    }
}

/// Mac 首页主卡的情景推荐版:原来的「叙事文案 + 封面拼贴」换成此刻情景下推荐的一整张
/// 专辑 —— 单张封面、情景标题(通勤路上 / 周末午后 / 睡前…)、推荐理由,整张播放、
/// 换一张,以及原有的随机播放整个曲库。推荐与 iPhone 首页、电视首页同源
/// (`AlbumRecommendationService`)。
struct MacHomeAlbumPickHero: View {
    let pick: AlbumRecommendation
    let album: Album
    let moment: ListeningMoment
    let canShowAnother: Bool
    let onPlay: () -> Void
    let onPlayNext: () -> Void
    let onAddToQueue: () -> Void
    let onAnother: () -> Void
    let onDismiss: () -> Void
    let onShuffleLibrary: () -> Void

    var body: some View {
        MacHomeHeroCard {
            Rectangle().fill(PMColor.bgElev)
        } content: {
            HStack(alignment: .center, spacing: 36) {
                MacHomeDetailLink(album: album) {
                    AlbumArtworkView(album: album, size: 240, cornerRadius: PMRadius.l)
                        .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
                }
                .pmScrollingHelp(Text("go_to_album"))
                .contextMenu { menu }

                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: moment.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))

                    MacHomeDetailLink(album: album) {
                        Text(verbatim: pick.title)
                            .font(.system(size: 36, weight: .bold))
                            .tracking(-0.7)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(verbatim: [pick.artistName, pick.detailLine].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)

                    Label(pick.reason.text, systemImage: "sparkles")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)

                    // 窗口窄时文字列放不下三颗带字按钮,后两颗收成只有图标的圆钮(悬停有说明)。
                    ViewThatFits(in: .horizontal) {
                        actionButtons(compact: false)
                        actionButtons(compact: true)
                    }
                    .padding(.top, 6)
                }
                Spacer(minLength: 0)
            }
            .id(pick.albumID)
            .pmAppearFade(.contentAppear)
        }
    }

    private func actionButtons(compact: Bool) -> some View {
        HStack(spacing: PMSpace.s10) {
            PMScrollingButton(action: onPlay) {
                Label("album_pick_play", systemImage: "play.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .background(PMColor.brand, in: Capsule())
                    .foregroundStyle(.white)
            }
            .shadow(color: PMColor.brand.opacity(0.45), radius: 10, y: 4)
            .accessibilityIdentifier("macHome.albumPick.play")

            glassButton("album_pick_another", symbol: "arrow.triangle.2.circlepath", compact: compact, action: onAnother)
                .disabled(!canShowAnother)
                .accessibilityIdentifier("macHome.albumPick.another")

            glassButton("shuffle_all", symbol: "shuffle", compact: compact, action: onShuffleLibrary)
        }
        .fixedSize()
    }

    @ViewBuilder
    private func glassButton(
        _ title: LocalizedStringKey,
        symbol: String,
        compact: Bool,
        action: @escaping () -> Void
    ) -> some View {
        if compact {
            PMScrollingButton(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.18), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.24), lineWidth: 0.5) }
                    .foregroundStyle(.white)
                    .contentShape(Circle())
            }
            .pmScrollingHelp(Text(title))
            .accessibilityLabel(Text(title))
        } else {
            PMScrollingButton(action: action) {
                Label(title, systemImage: symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(0.18), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.5) }
                    .foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button(action: onPlay) {
            Label("album_pick_play", systemImage: "play.fill")
        }
        Button(action: onPlayNext) {
            Label("album_pick_play_next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button(action: onAddToQueue) {
            Label("add_to_queue", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
        Divider()
        Button(action: onDismiss) {
            Label("album_pick_dismiss", systemImage: "hand.thumbsdown")
        }
    }
}

// MARK: - Continue listening section (standalone below Hero)

/// 首页独立的「接着听」区块:音乐队列、有声书、播客、电台各最多一张,最新的在前。
/// 采用紧凑横向信息卡并排在主卡下方,深浅色自适应,没有可接着听的内容时整块不占位。
struct MacHomeResumeSection: View {
    let books: SpokenWordBooksModel
    let onTuneIn: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(RadioStationsStore.self) private var radioStationsStore
    @State private var rowWidth: CGFloat = 0
    /// 最近一次听的播客,在后台算好放这里(`podcastResumeRefresh`);第一个答案回来之前没有播客卡。
    @State private var podcastResume: [PodcastResumeItem] = []

    private enum Card: Identifiable {
        case music(MusicSessionMemoryStore.Memory)
        case radio(RadioStation, lastPlayedAt: Date)
        case book(SpokenWordBook, songs: [Song])
        case podcast(PodcastResumeItem)

        var id: ListeningSpace {
            switch self {
            case .music: return .music
            case .radio: return .radio
            case .book: return .spokenWord
            case .podcast: return .podcast
            }
        }
    }

    private static var minTileWidth: CGFloat { 220 }

    var body: some View {
        let cards = resumeCards
        Group {
            if !cards.isEmpty {
                VStack(alignment: .leading, spacing: PMSpace.m) {
                    Text("home_continue_spaces_title")
                        .font(PMFont.sectionTitle)
                        .tracking(-0.3)
                        .foregroundStyle(PMColor.text)

                    cardsLayout(cards)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                            guard abs(rowWidth - width) > 0.5 else { return }
                            rowWidth = width
                        }
                }
                .pmAppearFade(.contentAppear)
            }
        }
        .podcastResumeRefresh($podcastResume, limit: 1, library: library)
    }

    @ViewBuilder
    private func cardsLayout(_ cards: [Card]) -> some View {
        let spacing = PMSpace.m
        let singleRowRequired = CGFloat(cards.count) * Self.minTileWidth
            + CGFloat(max(cards.count - 1, 0)) * spacing
        let twoColumnRequired = 2 * Self.minTileWidth + spacing

        if cards.count == 1, let only = cards.first {
            // 只有一张时对齐双栏统计卡片的一半宽,不把单张横条硬拉满整屏宽度。
            let maxSingleWidth = rowWidth > 0 ? max(300, min(520, (rowWidth - PMSpace.m16) / 2)) : 440
            tile(for: only)
                .frame(maxWidth: maxSingleWidth, alignment: .leading)
        } else if rowWidth == 0 || rowWidth >= singleRowRequired {
            HStack(spacing: spacing) {
                ForEach(cards) { bandTile($0) }
            }
        } else if cards.count > 2, rowWidth >= twoColumnRequired {
            VStack(spacing: spacing) {
                ForEach(Array(stride(from: 0, to: cards.count, by: 2)), id: \.self) { start in
                    HStack(spacing: spacing) {
                        ForEach(cards[start..<min(start + 2, cards.count)]) { bandTile($0) }
                    }
                }
            }
        } else {
            VStack(spacing: PMSpace.s10) {
                ForEach(cards) { tile(for: $0) }
            }
        }
    }

    private func bandTile(_ card: Card) -> some View {
        tile(for: card)
            .frame(minWidth: 0, idealWidth: Self.minTileWidth, maxWidth: .infinity)
    }

    private var resumeCards: [Card] {
        #if DEBUG
        if let cards = debugResumeCards { return cards }
        #endif
        var candidates: [ListeningResumeCandidate] = []
        var cardsBySpace: [ListeningSpace: Card] = [:]

        if let memory = player.musicSessionMemoryStore.memory,
           player.hasPlayableRememberedMusicSession {
            candidates.append(ListeningResumeCandidate(space: .music, lastListenedAt: memory.savedAt))
            cardsBySpace[.music] = .music(memory)
        }

        if let station = radioStationsStore.stations
            .filter({ $0.lastPlayedAt != nil })
            .max(by: { ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast) }),
           let lastPlayedAt = station.lastPlayedAt {
            candidates.append(ListeningResumeCandidate(space: .radio, lastPlayedAt: lastPlayedAt))
            cardsBySpace[.radio] = .radio(station, lastPlayedAt: lastPlayedAt)
        }

        if let entry = books.snapshot.nowListening,
           let lastListenedAt = entry.book.lastListenedAt,
           !entry.songs.isEmpty {
            candidates.append(ListeningResumeCandidate(space: .spokenWord, lastListenedAt: lastListenedAt))
            cardsBySpace[.spokenWord] = .book(entry.book, songs: entry.songs)
        }

        if let recent = podcastResume.first {
            candidates.append(ListeningResumeCandidate(space: .podcast, lastListenedAt: recent.position.updatedAt))
            cardsBySpace[.podcast] = .podcast(recent)
        }

        let playingSpace = MacListeningSpaceStyle.playingSpace(of: player)
        return ListeningResumePolicy.cards(
            from: candidates,
            playingSpace: playingSpace == .music ? nil : playingSpace,
            now: Date()
        )
        .compactMap { cardsBySpace[$0.space] }
    }

    #if DEBUG
    private var debugResumeCards: [Card]? {
        guard let raw = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_RESUME_CARDS"],
              !raw.isEmpty else { return nil }
        let song = library.catalogScopedSongs(.visibleMusic, limit: 1).first
        return raw.split(separator: ",").compactMap { name -> Card? in
            switch name.trimmingCharacters(in: .whitespaces) {
            case "radio":
                let station = RadioStation(id: "debug-radio", name: "Jazz FM 102.2", streamURL: "https://example.invalid/jazz")
                return .radio(station, lastPlayedAt: Date().addingTimeInterval(-2 * 3600))
            case "book":
                guard let song else { return nil }
                let item = SpokenWordBookItem(
                    id: song.id, title: "第三章", albumTitle: "三体 II：黑暗森林", artist: "刘慈欣",
                    duration: 3600, position: 1500, positionUpdatedAt: Date()
                )
                return SpokenWordBookGrouping.books(from: [item]).first.map { .book($0, songs: [song]) }
            case "podcast":
                guard let feed = URL(string: "https://example.invalid/feed"),
                      let enclosure = URL(string: "https://example.invalid/episode.mp3") else { return nil }
                let show = PodcastShow(id: "debug-show", feedURL: feed, title: "The Daily", subscribedAt: Date())
                let episode = PodcastEpisode(
                    id: "debug-episode", showID: show.id, guid: "debug-episode",
                    title: "The Firestorm Over a Rape Allegation at a Boarding School",
                    duration: 1800, enclosureURL: enclosure, firstSeenAt: Date()
                )
                return .podcast(PodcastResumeItem(
                    source: .subscription(episode, show),
                    position: .init(position: 0, duration: episode.duration ?? 0, updatedAt: Date())
                ))
            default:
                return nil
            }
        }
    }
    #endif

    @ViewBuilder
    private func tile(for card: Card) -> some View {
        let size = MacHomeResumeTileMetrics.artworkSize
        switch card {
        case .music(let memory):
            MacHomeResumeTile(
                space: .music,
                title: memory.title,
                subtitle: String(localized: "home_continue_music_queue"),
                progress: nil,
                action: { Task { await player.resumeMusicSession() } }
            ) {
                CachedArtworkView(
                    coverRef: memory.coverRef, songID: memory.songID,
                    size: size, cornerRadius: PMRadius.m, sourceID: memory.sourceID
                )
            }
        case .radio(let station, let lastPlayedAt):
            MacHomeResumeTile(
                space: .radio,
                title: station.name,
                subtitle: radioDetail(station, lastPlayedAt: lastPlayedAt),
                progress: nil,
                action: { onTuneIn(station) }
            ) {
                RadioStationArtworkContent(station: station, decodeSize: size)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: PMRadius.m, style: .continuous))
            }
        case .book(let book, let songs):
            let cover = songs.first { $0.id == book.resumeItemID } ?? songs[0]
            MacHomeResumeTile(
                space: .spokenWord,
                title: SpokenWordBookSupport.title(of: book),
                subtitle: MacHomeBookText.detail(book, library: library, player: player),
                progress: book.fractionComplete,
                action: {
                    SpokenWordBookSupport.play(book, songs: songs, from: nil, player: player)
                }
            ) {
                SpokenWordBookCover(
                    song: cover,
                    width: SpokenWordCoverLayout.width(forHeight: size),
                    cornerRadius: PMRadius.xs
                )
                .frame(width: size, height: size)
            }
        case .podcast(let recent):
            let position = recent.position.position
            let total = recent.position.duration
            MacHomeResumeTile(
                space: .podcast,
                title: recent.title,
                subtitle: podcastDetail(showTitle: recent.showTitle, position: position, total: total),
                progress: total > 0 ? min(1, position / total) : nil,
                action: {
                    recent.resume(player: player) { _ in
                        NotificationCenter.default.post(name: .primuseSelectSpokenWord, object: LibrarySection.podcasts)
                    }
                }
            ) {
                recent.artwork(size: size, cornerRadius: PMRadius.m)
            }
        }
    }

    private func radioDetail(_ station: RadioStation, lastPlayedAt: Date) -> String {
        let group = [station.folderName, station.tagNames?.first, station.sourceName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return [lastPlayedAt.formatted(.relative(presentation: .named)), group]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private func podcastDetail(showTitle: String, position: Double, total: Double) -> String {
        var parts = [showTitle]
        if total > 0, position > 0, total - position > 0 {
            parts.append(String(
                format: String(localized: "spoken_word_remaining_format"),
                ChapterTimeFormatter.string(from: total - position)
            ))
        }
        return parts.joined(separator: " · ")
    }
}

private extension ListeningResumeCandidate {
    init(space: ListeningSpace, lastPlayedAt: Date) {
        self.init(space: space, lastListenedAt: lastPlayedAt)
    }
}

private enum MacHomeResumeTileMetrics {
    static let artworkSize: CGFloat = 52
    static let playButtonSize: CGFloat = 32
}

private struct MacHomeResumeTile<Artwork: View>: View {
    let space: ListeningSpace
    let title: String
    let subtitle: String
    let progress: Double?
    let action: () -> Void
    @ViewBuilder let artwork: Artwork

    @State private var isHovered = false

    var body: some View {
        let tint = MacListeningSpaceStyle.color(for: space)
        let shape = RoundedRectangle(cornerRadius: PMRadius.l14, style: .continuous)
        PMScrollingButton(action: action) {
            HStack(spacing: PMSpace.m) {
                artwork
                    .frame(width: MacHomeResumeTileMetrics.artworkSize, height: MacHomeResumeTileMetrics.artworkSize)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: space.systemImage)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(tint)
                        Text(space.titleKey)
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.3)
                            .foregroundStyle(PMColor.textMuted)
                    }
                    .lineLimit(1)
                    Text(verbatim: title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                playGlyph(tint: tint)
            }
            .padding(.vertical, 10)
            .padding(.leading, 10)
            .padding(.trailing, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PMColor.bgElev, in: shape)
            .overlay {
                if isHovered {
                    shape.fill(PMColor.rowHover)
                }
            }
            .overlay {
                shape.strokeBorder(isHovered ? tint.opacity(0.35) : PMColor.cardBorder, lineWidth: 0.5)
            }
            .contentShape(shape)
        }
        .pmScrollingOnHover { hovering in
            pmWithAnimation(.hover) { isHovered = hovering }
        }
        .pmScrollingHelp(Text("home_continue_spaces_hint"))
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("home_continue_spaces_hint"))
    }

    private func playGlyph(tint: Color) -> some View {
        ZStack {
            Circle()
                .fill(isHovered ? tint : PMColor.glassBtn)
                .padding(3)
            if let progress {
                Circle()
                    .inset(by: 1)
                    .stroke(PMColor.divider, lineWidth: 2)
                Circle()
                    .inset(by: 1)
                    .trim(from: 0, to: max(0.02, min(1, progress)))
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            Image(systemName: "play.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(isHovered ? .white : PMColor.text)
                .offset(x: 1)
        }
        .frame(width: MacHomeResumeTileMetrics.playButtonSize, height: MacHomeResumeTileMetrics.playButtonSize)
        .accessibilityHidden(true)
    }
}
#endif
