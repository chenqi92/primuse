#if os(tvOS)
import PrimuseKit
import SwiftUI

extension SongCommentQuery {
    /// 正在播放的这首拿去查评论的条件（评论页和播放页横幅共用，命中同一份缓存）。
    @MainActor
    static func tvNowPlaying(_ store: TVStore) -> SongCommentQuery? {
        let np = store.nowPlaying
        let title = np.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let songID = store.currentSongID ?? np.songID
        let id = songID.isEmpty ? "\(title)|\(np.artist)" : songID
        return SongCommentQuery(
            songID: id,
            title: title,
            artist: np.artist.isEmpty ? nil : np.artist,
            album: np.album.isEmpty ? nil : np.album,
            duration: store.duration > 0 ? store.duration : nil
        )
    }
}

/// 横幅上接力的一段：一条评论的第一段带作者和点赞，长评论后面切出来的几段只有正文、紧挨着放。
struct TVCommentTickerPiece: TVTickerItem {
    let id: String
    let author: String?
    let likedCount: Int?
    let text: String
    let spacingBefore: Double
}

/// 播放页歌词栏底部的评论横幅：这首歌的热评一条接一条从右往左匀速滚过，整条不截断
/// （「更多」里开关，只存本机，默认关）。
///
/// 换歌时先淡出旧的，取到新的再淡入；没配评论服务、取不到、为空都不显示，也不报错。热门第一页即可，
/// 用 `SongCommentService` 自己的缓存，不另存一份。不可聚焦、不抢焦点，读屏不念（评论在「更多」里看）。
/// 开着「减弱动态效果」时不滚，一次换一条。
struct TVSongCommentTicker: View, @MainActor Equatable {
    /// 正在放的这首；电台、有声内容时为 nil。
    let songID: String?
    let query: SongCommentQuery?
    /// 播放页此刻露在外面：没被别的层、货架或全屏效果盖住。
    let isActive: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.songID == rhs.songID && lhs.query == rhs.query && lhs.isActive == rhs.isActive
    }

    @AppStorage(SongCommentTickerPolicy.bannerEnabledKey)
    private var isEnabled = SongCommentTickerPolicy.bannerEnabledByDefault
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var servers = CommentAPIServerStore.shared
    @State private var moderation = SongCommentModerationStore.shared
    /// 取回来的第一页（只这一首，有上限）。屏蔽名单变了据此重排，不用再取。
    @State private var fetched: (hot: [SongCommentItem], regular: [SongCommentItem])?
    @State private var entries: [SongCommentTickerEntry] = []
    /// 换一批就换一个，接力从头开始。
    @State private var round = UUID()
    @State private var isShown = false
    /// 减弱动态效果时：一条都放不下一行就不显示。
    @State private var hasFittingEntry = true

    private struct FetchKey: Equatable {
        let songID: String?
        let serversRevision: UInt
        let wanted: Bool
    }

    private var wantsComments: Bool {
        isEnabled && servers.hasEnabledServers && songID != nil
    }

    private var isRunning: Bool {
        isActive && scenePhase == .active
    }

    var body: some View {
        ZStack {
            if wantsComments, !entries.isEmpty, hasFittingEntry || !reduceMotion {
                banner
                    .opacity(isShown ? 1 : 0)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: FetchKey(songID: songID, serversRevision: servers.revision, wanted: wantsComments)) {
            await reload()
        }
        .onChange(of: moderation.moderation) { _, _ in rebuild() }
    }

    private var banner: some View {
        Group {
            if reduceMotion {
                TVCommentTickerFader(entries: entries, isRunning: isRunning, hasFittingEntry: $hasFittingEntry)
            } else {
                TVTickerRelay(items: pieces, speed: SongCommentTickerPolicy.bannerSpeed, isRunning: isRunning) { piece in
                    TVCommentTickerPieceView(piece: piece)
                }
                .mask(edgeFade)
            }
        }
        .id(round)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(colorScheme == .dark ? Color.black.opacity(0.32) : Color.white.opacity(0.55), in: Capsule())
    }

    /// 两头各 40 点渐隐，字从边上淡进淡出，不在胶囊边沿被齐刷刷切断。
    private var edgeFade: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(0), .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: 40)
            Color.black
            LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(width: 40)
        }
    }

    /// 一条评论切成的几段：第一段前面带作者和点赞，和上一条之间空一截；后面几段紧挨着。
    private var pieces: [TVCommentTickerPiece] {
        entries.flatMap { entry in
            entry.segments.enumerated().map { index, text in
                TVCommentTickerPiece(
                    id: "\(entry.id)#\(index)",
                    author: index == 0 ? entry.author : nil,
                    likedCount: index == 0 ? entry.likedCount : nil,
                    text: text,
                    spacingBefore: index == 0 ? SongCommentTickerPolicy.bannerSpacing : 0
                )
            }
        }
    }

    /// 换歌（或开关、评论服务变了）：旧的先淡出，等一下（连着切歌时不白取），再取这一首的热评。
    private func reload() async {
        if !entries.isEmpty {
            withAnimation(.easeOut(duration: 0.3)) { isShown = false }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            entries = []
            fetched = nil
        }
        guard wantsComments, let query else { return }
        try? await Task.sleep(for: .milliseconds(800))
        let enabledServers = servers.enabledServers
        guard !Task.isCancelled, !enabledServers.isEmpty else { return }
        let result = try? await SongCommentService.shared.fetchFirstPage(
            query: query, servers: enabledServers, preferredServerID: nil, sort: .hot
        )
        guard !Task.isCancelled, let result else { return }
        fetched = (result.page.hotComments, result.page.comments)
        rebuild()
    }

    /// 按屏蔽名单重排这一批；有变化才从头接力，有内容才淡入。
    private func rebuild() {
        guard let fetched else { return }
        let next = SongCommentTickerPolicy.bannerEntries(
            hot: moderation.filter(fetched.hot), regular: moderation.filter(fetched.regular)
        )
        guard next != entries else { return }
        hasFittingEntry = true
        // 横幅是这一下才插进来的：插入和显隐放在同一个动画里，才是淡入而不是一下子冒出来。
        withAnimation(.easeIn(duration: 0.4)) {
            entries = next
            round = UUID()
            isShown = !next.isEmpty
        }
    }
}

/// 横幅上的一段：作者、点赞、正文排一行，不换行不截断。
private struct TVCommentTickerPieceView: View {
    let piece: TVCommentTickerPiece

    var body: some View {
        HStack(spacing: 14) {
            if let author = piece.author {
                Text(verbatim: author)
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(TVColor.text)
                if let likes = piece.likedCount {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.thumbsup")
                            .font(.system(size: 18, weight: .medium))
                        Text(verbatim: CommentAPIServerPolicy.compactLikeCount(likes))
                            .tvFont(.meta)
                            .monospacedDigit()
                    }
                    .foregroundStyle(TVColor.textMuted)
                }
            }
            Text(verbatim: piece.text)
                .tvFont(.caption)
                .foregroundStyle(TVColor.text.opacity(0.92))
        }
        .lineLimit(1)
    }
}

/// 开着「减弱动态效果」时的横幅：一次一条，停几秒淡入淡出地换下一条。
/// 一行放不下的跳过（量过宽度，不截断）；一条都放不下就告诉外面不显示。
private struct TVCommentTickerFader: View {
    let entries: [SongCommentTickerEntry]
    let isRunning: Bool
    @Binding var hasFittingEntry: Bool

    @State private var viewportWidth: Double = 0
    @State private var widths: [String: Double] = [:]
    @State private var current: Int?

    private var fitting: [Int] {
        guard viewportWidth > 0 else { return [] }
        return entries.indices.filter { index in
            widths[entries[index].id].map { $0 <= viewportWidth } ?? false
        }
    }

    private struct LoopKey: Equatable {
        var isRunning: Bool
        var fitting: [Int]
    }

    var body: some View {
        ZStack(alignment: .leading) {
            // 撑住一行的高度：换条的淡入淡出之间横幅不跟着变高变矮。
            Text(verbatim: " ").tvFont(.caption).hidden()
            if let current, entries.indices.contains(current) {
                TVCommentTickerPieceView(piece: piece(entries[current]))
                    .id(entries[current].id)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .leading) {
            if widths.count < entries.count {
                ZStack(alignment: .leading) {
                    ForEach(entries) { entry in
                        TVCommentTickerPieceView(piece: piece(entry))
                            .fixedSize()
                            .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { widths[entry.id] = $0 }
                    }
                }
                .hidden()
            }
        }
        .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { viewportWidth = $0 }
        .onChange(of: fitting) { _, fitting in
            if widths.count == entries.count, viewportWidth > 0 { hasFittingEntry = !fitting.isEmpty }
        }
        .task(id: LoopKey(isRunning: isRunning, fitting: fitting)) {
            let order = fitting
            guard !order.isEmpty else { return }
            if current.map({ !order.contains($0) }) ?? true { current = order[0] }
            guard isRunning else { return }
            while !Task.isCancelled, let shown = current {
                let hold = SongCommentTickerPolicy.reducedMotionHoldSeconds(characterCount: entries[shown].text.count)
                do { try await Task.sleep(for: .seconds(hold)) } catch { return }
                let position = order.firstIndex(of: shown) ?? 0
                withAnimation(.easeInOut(duration: 0.35)) { current = order[(position + 1) % order.count] }
            }
        }
    }

    private func piece(_ entry: SongCommentTickerEntry) -> TVCommentTickerPiece {
        TVCommentTickerPiece(id: entry.id, author: entry.author, likedCount: entry.likedCount, text: entry.text, spacingBefore: 0)
    }
}
#endif
