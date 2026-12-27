import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 排序栏与多源切换

struct SongCommentsToolbarBar: View {
    let session: SongCommentsSession
    let servers: [CommentAPIServer]
    let appearance: NowPlayingAppearance?
    let onSelectSort: (SongCommentSort) -> Void
    let onSelectServer: (String?) -> Void
    var onManageServers: (() -> Void)? = nil

    @Namespace private var sortPillNamespace
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    private var primaryColor: Color {
        appearance?.primary ?? .primary
    }

    private var secondaryColor: Color {
        appearance?.secondary ?? .secondary
    }

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(SongCommentSort.allCases) { option in
                    let selected = session.sort == option
                    Button {
                        tapGuard.perform {
                            guard session.sort != option else { return }
                            withAnimation(.snappy(duration: 0.24)) {
                                onSelectSort(option)
                            }
                        }
                    } label: {
                        Text(option == .hot ? LocalizedStringKey("comments_sort_hot") : LocalizedStringKey("comments_sort_latest"))
                            .font(.subheadline.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? primaryColor : secondaryColor)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    Capsule()
                                        .fill(primaryColor.opacity(appearance == nil ? 0.12 : 0.18))
                                        .matchedGeometryEffect(id: "sortPill", in: sortPillNamespace)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(primaryColor.opacity(appearance == nil ? 0.06 : 0.09), in: Capsule())

            Spacer(minLength: 4)

            if servers.count > 1 {
                Menu {
                    Button {
                        onSelectServer(nil)
                    } label: {
                        if session.selectedServerID == nil {
                            Label("comments_source_auto", systemImage: "checkmark")
                        } else {
                            Text("comments_source_auto")
                        }
                    }
                    Divider()
                    ForEach(servers) { server in
                        Button {
                            onSelectServer(server.id)
                        } label: {
                            if session.selectedServerID == server.id {
                                Label(server.displayTitle, systemImage: "checkmark")
                            } else {
                                Text(verbatim: server.displayTitle)
                            }
                        }
                    }
                    if let onManageServers {
                        Divider()
                        Button(action: onManageServers) {
                            Label("comments_service_title", systemImage: "slider.horizontal.3")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "server.rack")
                            .font(.caption2.weight(.semibold))
                        Text(verbatim: activeServerChipLabel)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(secondaryColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(primaryColor.opacity(appearance == nil ? 0.07 : 0.11), in: Capsule())
                }
                .buttonStyle(.plain)
            } else if let onManageServers {
                Button {
                    tapGuard.perform(onManageServers)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(secondaryColor)
                        .frame(width: 28, height: 28)
                        .background(primaryColor.opacity(appearance == nil ? 0.07 : 0.11), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("comments_service_title"))
            }
        }
        .nowPlayingCarouselHorizontalRegion()
    }

    private var activeServerChipLabel: String {
        if let selectedID = session.selectedServerID,
           let matched = servers.first(where: { $0.id == selectedID }) {
            return matched.displayTitle
        }
        if let active = session.activeServer {
            return active.displayTitle
        }
        return String(localized: "comments_source_auto")
    }
}

// MARK: - 评论内容流

/// 评论页排成两栏时,这一份评论流放哪一栏(`SongCommentsPresentationPolicy.usesTwoColumns`)。
enum SongCommentsColumn {
    /// 一栏:我的评论、热评、全部评论从上往下。
    case single
    /// 两栏的左栏:我的评论、热评。
    case leading
    /// 两栏的右栏:全部评论与翻页;加载、失败、没有评论的状态页也在这一栏。
    case trailing
}

struct SongCommentsStreamBody: View {
    let song: Song?
    let query: SongCommentQuery?
    let session: SongCommentsSession
    let serverStore: CommentAPIServerStore
    let moderationStore: SongCommentModerationStore
    let appearance: NowPlayingAppearance?
    let isCarousel: Bool
    /// 开着「评分与评论」时,最上面先放「我的评论」。
    var showsMine = false
    /// 没配评论服务、只有自己那一块时,提示里「添加评论服务」的去处(弹框要先收起自己再跳)。
    var onOpenServiceSettings: () -> Void = {}
    var column: SongCommentsColumn = .single

    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    private var primaryColor: Color { appearance?.primary ?? .primary }
    private var secondaryColor: Color { appearance?.secondary ?? .secondary }
    private var tertiaryColor: Color { appearance?.tertiary ?? Color.secondary.opacity(0.72) }

    var body: some View {
        Group {
            if !serverStore.hasEnabledServers, column == .trailing {
                SongCommentsServiceHint(appearance: appearance, onOpenSettings: onOpenServiceSettings)
            } else if !serverStore.hasEnabledServers {
                ScrollView(.vertical) {
                    VStack(spacing: 8) {
                        mine(inList: false)
                        if column == .single {
                            SongCommentsServiceHint(appearance: appearance, onOpenSettings: onOpenServiceSettings)
                        }
                    }
                    .padding(.bottom, 28)
                }
            } else if column == .leading {
                leadingColumn
            } else {
                serviceComments
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 两栏的左栏:我的评论和精彩热评。评论服务还在加载、失败或没有评论时,状态页在右栏。
    private var leadingColumn: some View {
        let hot = session.visibleSections(using: moderationStore).hot
        return ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                mine(inList: true)
                if !hot.isEmpty {
                    sectionHeader(title: LocalizedStringKey("comments_section_hot"), symbol: "flame.fill", accent: Color.orange)
                    ForEach(hot) { item in
                        commentRow(item, showsDivider: true)
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 28)
        }
        #if os(iOS)
        .refreshable {
            session.load(query: query, store: serverStore, forceRefresh: true)
        }
        #endif
    }

    /// 评论服务返回的评论:加载、失败、没有评论时各有一个状态页,「我的评论」照样在最上面。
    @ViewBuilder
    private var serviceComments: some View {
        let sections = session.visibleSections(using: moderationStore)
        let hasVisibleItems = !sections.hot.isEmpty || !sections.regular.isEmpty

        switch session.phase {
        case .idle where !hasVisibleItems, .loading where !hasVisibleItems:
            VStack(spacing: 0) {
                mine(inList: false)
                SongCommentSkeletonList(appearance: appearance, isCarousel: isCarousel)
            }
        case .failed(let message) where !hasVisibleItems:
            VStack(spacing: 0) {
                mine(inList: false)
                stateView(
                    symbol: "exclamationmark.bubble",
                    title: LocalizedStringKey("comments_load_failed"),
                    detail: message,
                    actionTitle: LocalizedStringKey("comments_retry")
                ) {
                    session.load(query: query, store: serverStore, forceRefresh: true)
                }
            }
        case .empty where !hasVisibleItems, .loaded where !hasVisibleItems:
            VStack(spacing: 0) {
                mine(inList: false)
                stateView(
                    symbol: "bubble.left.and.text.bubble.right",
                    title: LocalizedStringKey("comments_empty_title"),
                    detail: nil,
                    actionTitle: LocalizedStringKey("comments_refresh")
                ) {
                    session.load(query: query, store: serverStore, forceRefresh: true)
                }
            }
        default:
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: isCarousel ? 10 : 0) {
                    mine(inList: true)
                    if column == .single, !sections.hot.isEmpty {
                        sectionHeader(
                            title: LocalizedStringKey("comments_section_hot"),
                            symbol: "flame.fill",
                            accent: Color.orange
                        )
                        ForEach(sections.hot) { item in
                            commentRow(item, showsDivider: !isCarousel)
                        }
                    }

                    if !sections.regular.isEmpty {
                        if column == .single, !sections.hot.isEmpty {
                            sectionHeader(
                                title: LocalizedStringKey("comments_section_all"),
                                symbol: "text.bubble",
                                accent: secondaryColor
                            )
                            .padding(.top, isCarousel ? 8 : 6)
                        }
                        ForEach(EnumeratedRows(sections.regular), id: \.element.id) { index, item in
                            commentRow(item, showsDivider: !isCarousel && index < sections.regular.count - 1)
                                .onAppear {
                                    if index >= sections.regular.count - 3 {
                                        session.loadMore(query: query)
                                    }
                                }
                        }
                    }

                    paginationFooter
                }
                .padding(.horizontal, isCarousel ? 14 : 0)
                .padding(.top, isCarousel ? 2 : 4)
                .padding(.bottom, 28)
            }
            #if os(iOS)
            .refreshable {
                session.load(query: query, store: serverStore, forceRefresh: true)
            }
            #endif
        }
    }

    /// 「我的评论」。弹框里左右留 18,和下面的评论卡片对齐;转轮里列表外面那层已经留了 14,列表外的要自己留。
    @ViewBuilder
    private func mine(inList: Bool) -> some View {
        if showsMine, column != .trailing, let song {
            SongMyCommentsSection(song: song, appearance: appearance, isCarousel: isCarousel)
                .padding(.horizontal, isCarousel ? (inList ? 0 : 14) : 18)
                .padding(.top, isCarousel ? 2 : 10)
                .padding(.bottom, isCarousel ? 4 : 6)
        }
    }

    private func sectionHeader(title: LocalizedStringKey, symbol: String, accent: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primaryColor)
        }
        .padding(.horizontal, isCarousel ? 4 : 18)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func commentRow(_ item: SongCommentItem, showsDivider: Bool) -> some View {
        SongCommentCardView(
            item: item,
            appearance: appearance,
            isCarouselCard: isCarousel,
            showsDivider: showsDivider,
            onCopy: {
                copyComment(item.content)
                session.showToast(String(localized: "comments_copied"))
            },
            onHide: {
                withAnimation(.snappy(duration: 0.25)) {
                    moderationStore.hideComment(id: item.id)
                }
                session.showToast(String(localized: "comments_hidden_toast"))
            },
            onBlockAuthor: {
                withAnimation(.snappy(duration: 0.25)) {
                    moderationStore.blockAuthor(key: item.authorBlockKey, displayName: item.authorName)
                }
                session.showToast(String(localized: "comments_blocked_author_toast"))
            }
        )
    }

    @ViewBuilder
    private var paginationFooter: some View {
        HStack {
            Spacer()
            if session.isLoadingMore {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("comments_loading_more")
                        .font(.caption)
                        .foregroundStyle(tertiaryColor)
                }
                .padding(.vertical, 16)
            } else if let error = session.loadMoreError {
                Button {
                    tapGuard.perform { session.loadMore(query: query) }
                } label: {
                    Label(error, systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(secondaryColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(primaryColor.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 14)
            } else if session.hasMore {
                Button {
                    tapGuard.perform { session.loadMore(query: query) }
                } label: {
                    Text("comments_load_more")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(secondaryColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(primaryColor.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 14)
            } else {
                Text(verbatim: session.stoppedAtLimit
                    ? String(format: String(localized: "comments_end_at_limit_format"), SongCommentsSession.maxCachedComments)
                    : String(localized: "comments_end_of_list"))
                    .font(.caption)
                    .foregroundStyle(tertiaryColor)
                    .padding(.vertical, 16)
            }
            Spacer()
        }
    }

    private func stateView(
        symbol: String,
        title: LocalizedStringKey,
        detail: String?,
        actionTitle: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(tertiaryColor)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(primaryColor)
            if let detail, !detail.isEmpty {
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(secondaryColor)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 28)
            }
            Button {
                tapGuard.perform(action)
            } label: {
                Text(actionTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(primaryColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(primaryColor.opacity(0.11), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func copyComment(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}
