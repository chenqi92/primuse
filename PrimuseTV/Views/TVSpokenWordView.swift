#if os(tvOS)
import SwiftUI
import PrimuseKit

protocol TVSpokenWordCardSource: SpokenWordShelfBook {
    var coverSongID: String { get }
    var chapterCount: Int { get }
    var finishedCount: Int { get }
    var remainingDuration: TimeInterval? { get }
}

extension TVSpokenWordShelfItem: TVSpokenWordCardSource {}
extension SpokenWordBook: TVSpokenWordCardSource {
    var coverSongID: String { resumeItemID ?? items.first?.id ?? "" }
}

@MainActor
enum TVSpokenWordBooks {
    /// 作者 · 已听完几章。
    static func subtitle(_ book: some TVSpokenWordCardSource, isPodcast: Bool = false, author: String? = nil) -> String {
        var parts: [String] = []
        if let author = author ?? book.author { parts.append(author) }
        if isPodcast {
            parts.append(String(format: String(localized: "podcast_episode_count %lld"), book.chapterCount))
        } else if book.chapterCount > 1 {
            parts.append(String(
                format: String(localized: "spoken_word_book_progress_format"),
                book.finishedCount,
                book.chapterCount
            ))
        }
        return parts.joined(separator: " · ")
    }

    static func remaining(_ book: some TVSpokenWordCardSource) -> String? {
        guard let remaining = book.remainingDuration, remaining > 0 else { return nil }
        return String(
            format: String(localized: "spoken_word_remaining_format"),
            duration(remaining)
        )
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: max(60, seconds)) ?? TVFmt.time(seconds)
    }
}

/// 目录暂时不可读时保留上一份书架。扫描中连续写入时合并刷新。
private struct TVSpokenWordShelfRefresh: ViewModifier {
    let kind: TVSpokenWordShelfKind
    @Environment(TVStore.self) private var store
    @State private var storeChanges = 0

    private struct Identity: Equatable {
        let kind: TVSpokenWordShelfKind
        let scanning: Bool
        let catalogRevision: UInt64?
        let disabledSources: Set<String>
        let orderRevision: Int
        let storeChanges: Int
    }

    func body(content: Content) -> some View {
        let library = store.library
        let shelf = store.spokenWordShelf(kind)
        let scanning = store.activeScanSourceID != nil
        let revisions = library.catalogHost?.revisions
        let identity = Identity(
            kind: kind, scanning: scanning,
            catalogRevision: revisions?.isReadable == true ? (scanning ? 0 : revisions?.books) : nil,
            disabledSources: library.disabledSourceIDs,
            orderRevision: SpokenWordChapterOrderStore.shared.revision, storeChanges: storeChanges
        )
        content
            .task(id: identity) {
                if shelf.isPrepared { try? await Task.sleep(for: .milliseconds(300)) }
                // 扫描连续写入时，给正在读的书架留出完成的机会。扫描结束会立即按最新版本补一次。
                repeat {
                    await shelf.refresh(kind, in: library)
                    guard scanning, !Task.isCancelled else { return }
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                } while !Task.isCancelled
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseSpokenWordDidChange)) { _ in
                storeChanges &+= 1
            }
    }
}

extension View {
    func tvSpokenWordShelfRefresh(_ kind: TVSpokenWordShelfKind) -> some View {
        modifier(TVSpokenWordShelfRefresh(kind: kind))
    }
}

// MARK: - 「有声」页

/// 「有声」页的记忆:关掉章节页时焦点回到哪张书封,以及换页签回来时两节的展开状态。
/// 按书卡片开播不离开这一页,播放页盖在当前这一层上。
/// 普通引用类型而非 @Observable,同 `TVHomeBrowseMemory`。
@MainActor
final class TVSpokenWordReturnMemory {
    /// 打开章节页的那张卡片(带所在那一节前缀的焦点 id)。
    var cardID: String?
    /// 「已听完」「已归档」两节展开着没有。
    var showsFinished = false
    var showsArchived = false
}

/// tvOS「有声」一级页:「在听」一排大卡 + 书架封面网格 + 收起的「已听完」。
/// 选一本书就按章节顺序把整本书放进队列,从上次听到的那一章、那一秒接着播。
struct TVSpokenWordView: View {
    @Environment(TVStore.self) private var store
    var openPlayer: () -> Void = {}
    /// 书的详情页(章节列表)弹层在不在:TVRoot 据此停掉播放快捷键、压住焦点换页。
    /// 关掉以后焦点由这一页自己放回打开它的那张卡片。
    var onModalActivityChanged: (Bool) -> Void = { _ in }
    /// 返回位置,由 TVRoot 持有。
    var memory = TVSpokenWordReturnMemory()

    @State private var selectedBook: TVSpokenWordShelfItem?
    @State private var playTask: Task<Void, Never>?
    @State private var showsFinished = false
    @State private var showsArchived = false
    /// 要把焦点放回的那张卡片,放完清空。
    @State private var pendingCardFocus: String?
    @FocusState private var focusedCard: String?

    // 书封是方的:一行五本,与电台墙同一把尺子(见 `TVBrowseGridMetrics`)。
    private let gridMetrics = TVBrowseGridMetrics.spokenWord

    var body: some View {
        let spokenStore = SpokenWordStore.shared
        let shelfModel = store.spokenWordShelf(.books)
        let books = shelfModel.books
        // 归档的书只在最下面那一节,不进在听、书架和已听完。
        let archivedIDs = spokenStore.archivedBookIDs
        let active = books.filter { !archivedIDs.contains($0.id) }
        let archived = books.filter { archivedIDs.contains($0.id) }
        // 正在放的那本排第一,还没记下进度的也算(#349)。
        let listening = SpokenWordNowListeningPolicy.row(active, playingBookID: store.currentSpokenWordBookID)
        let shelf = active.filter { !$0.isFinished }
        let finished = active.filter(\.isFinished)

        GeometryReader { geo in
            let cell = gridMetrics.cellWidth(pageWidth: geo.size.width)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 34) {
                        HStack(alignment: .firstTextBaseline, spacing: 18) {
                            Text(String(localized: "listening_space_spoken_word"))
                                .tvFont(.pageTitle)
                                .foregroundStyle(TVColor.text)
                            if !books.isEmpty {
                                Text(String(format: String(localized: "tv_spoken_word_book_count"), books.count))
                                    .tvFont(.caption)
                                    .foregroundStyle(TVColor.textFaint)
                            }
                        }
                        .padding(.horizontal, 14)

                        if !shelfModel.isPrepared {
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: 520)
                        } else if books.isEmpty {
                            TVEmptyState(
                                icon: "books.vertical",
                                title: String(localized: "tab_spoken_word"),
                                subtitle: String(localized: "spoken_word_empty_hint")
                            )
                            .frame(maxWidth: .infinity, minHeight: 520)
                        } else {
                            if !listening.isEmpty {
                                TVRow(label: String(localized: "tv_spoken_word_listening"), loadsLazily: true) {
                                    ForEach(listening) { book in
                                        let cardID = Self.cardID(book, section: "listening")
                                        TVSpokenWordListeningCard(
                                            book: book, focusBinding: $focusedCard, focusID: cardID
                                        ) { play(book) }
                                            .contextMenu { bookMenu(book, cardID: cardID) }
                                            .id(cardID)
                                    }
                                }.padding(.leading, 14)
                            }
                            if !shelf.isEmpty {
                                section(
                                    title: String(localized: "tv_spoken_word_bookshelf"),
                                    books: shelf,
                                    cell: cell,
                                    id: "shelf"
                                )
                            }
                            if !finished.isEmpty {
                                collapsibleSection(
                                    title: String(localized: "spoken_word_finished"),
                                    books: finished,
                                    isExpanded: $showsFinished,
                                    cell: cell,
                                    id: "finished"
                                )
                            }
                            if !archived.isEmpty {
                                collapsibleSection(
                                    title: String(localized: "spoken_word_archived_section"),
                                    books: archived,
                                    isExpanded: $showsArchived,
                                    cell: cell,
                                    id: "archived"
                                )
                            }
                        }
                    }
                    .padding(.horizontal, TVSpace.pageH - 14)
                    .tvPageTop(extra: 8)
                    .padding(.bottom, TVSpace.pageBottom)
                }
                .focusSection()
                .tvRestoresFocus(
                    to: pendingCardFocus, in: $focusedCard,
                    reveal: { if let pendingCardFocus { proxy.scrollTo(pendingCardFocus, anchor: .center) } },
                    onSettled: { pendingCardFocus = nil }
                )
            }
        }
        .background(TVColor.bg)
        // 在章节页里开播:播放页盖在章节页上,关掉后回到那一章。
        .tvFullScreenCover(item: $selectedBook, onDismiss: finishDetailDismissal) { book in
            TVSpokenWordBookDetailLoader(card: book, kind: .books, openPlayer: openPlayer)
                .environment(store)
        }
        .onChange(of: selectedBook != nil) { _, active in onModalActivityChanged(active) }
        .onDisappear {
            playTask?.cancel()
            if selectedBook != nil { onModalActivityChanged(false) }
        }
        .onChange(of: showsFinished) { _, value in memory.showsFinished = value }
        .onChange(of: showsArchived) { _, value in memory.showsArchived = value }
        .onAppear(perform: restoreExpandedSections)
        .tvSpokenWordShelfRefresh(.books)
        .accessibilityIdentifier("tv.spokenWord.page")
    }

    private func section(title: String, books: [TVSpokenWordShelfItem], cell: CGFloat, id: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).tvFont(.sectionTitle).foregroundStyle(TVColor.text)
                .padding(.horizontal, 14)
            grid(books, cell: cell, section: id)
        }
    }

    private func collapsibleSection(
        title: String,
        books: [TVSpokenWordShelfItem],
        isExpanded: Binding<Bool>,
        cell: CGFloat,
        id: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            TVPillButton(
                title: title + " · \(books.count)",
                systemImage: isExpanded.wrappedValue ? "chevron.down" : "chevron.right",
                isSelected: isExpanded.wrappedValue
            ) {
                isExpanded.wrappedValue.toggle()
            }
            .padding(.horizontal, 14)
            if isExpanded.wrappedValue {
                grid(books, cell: cell, section: id)
            }
        }
    }

    private func grid(_ books: [TVSpokenWordShelfItem], cell: CGFloat, section: String) -> some View {
        LazyVGrid(columns: gridMetrics.gridItems(cell: cell), alignment: .leading, spacing: gridMetrics.gap) {
            ForEach(books) { book in
                let cardID = Self.cardID(book, section: section)
                TVSpokenWordBookCard(
                    book: book, width: cell, focusBinding: $focusedCard, focusID: cardID
                ) { play(book) }
                    .contextMenu { bookMenu(book, cardID: cardID) }
                    .id(cardID)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 20)
    }

    /// 同一本书可能同时在「在听」和书架里:焦点 id 带上所在那一节。
    private static func cardID(_ book: TVSpokenWordShelfItem, section: String) -> String {
        section + ":" + book.id
    }

    @ViewBuilder
    private func bookMenu(_ book: TVSpokenWordShelfItem, cardID: String) -> some View {
        Button { play(book) } label: {
            Label(
                book.canContinue
                    ? String(localized: "spoken_word_continue")
                    : String(localized: "spoken_word_start"),
                systemImage: "play.fill"
            )
        }
        Button {
            memory.cardID = cardID
            selectedBook = book
        } label: {
            Label(String(localized: "tv_spoken_word_chapters"), systemImage: "list.bullet")
        }
        let isArchived = SpokenWordStore.shared.isArchived(bookID: book.id)
        Button {
            SpokenWordStore.shared.setArchived(!isArchived, bookIDs: [book.id])
        } label: {
            Label(
                isArchived ? String(localized: "spoken_word_unarchive") : String(localized: "spoken_word_archive"),
                systemImage: isArchived ? "tray.and.arrow.up" : "archivebox"
            )
        }
    }

    /// 按书卡片:从上次听到的那一章接着放,播放页盖在这一页上。
    private func play(_ card: TVSpokenWordShelfItem) {
        playTask?.cancel()
        playTask = Task {
            guard let book = await store.loadSpokenWordBook(card, kind: .books), !Task.isCancelled else { return }
            if let pagedRef = ServerPagedBookReference.catalogOnlyReference(for: book) {
                if await store.resolveAndPlayPagedSpokenWordFromShelf(reference: pagedRef, resume: true), !Task.isCancelled {
                    openPlayer()
                }
                return
            }
            if store.playSpokenWordBook(songIDs: book.items.map(\.id), startingAt: book.resumeItemID, resume: true) {
                openPlayer()
            }
        }
    }

    /// 章节页按 Menu 关掉:焦点回到打开它的那张卡片。
    private func finishDetailDismissal() {
        onModalActivityChanged(false)
        pendingCardFocus = memory.cardID
    }

    /// 有声页出现(换页签回来):展开上次展开着的那两节。
    private func restoreExpandedSections() {
        if memory.showsFinished { showsFinished = true }
        if memory.showsArchived { showsArchived = true }
    }
}

// MARK: - 卡片

/// 一本书的封面:用第一章的封面(有声书的章节通常共用一张)。按书的形状画成
/// 方框(`SpokenWordCoverLayout`),封面整张放进去,竖版的书封不裁也不拉伸。
struct TVSpokenWordCover<Book: TVSpokenWordCardSource>: View {
    @Environment(TVStore.self) private var store
    let book: Book
    /// 封面宽度;高度按书的比例算。
    let size: CGFloat
    var radius: CGFloat = TVRadius.cover
    var isPodcast = false

    var body: some View {
        let songID = book.coverSongID
        let song = store.song(songID)
        let palette = store.artworkColors(forSongID: songID)
        TVArtworkView(
            coverKey: song?.albumID ?? "",
            artist: book.author ?? song?.artist ?? "",
            album: book.title,
            songID: songID,
            coverRef: song?.coverRef,
            tint: palette?.primary ?? (isPodcast ? TVColor.podcastSpace : TVColor.spokenWordSpace),
            tint2: palette?.secondary ?? .black,
            glyph: book.title.isEmpty ? "♪" : String(book.title.prefix(1)),
            placeholderKind: isPodcast ? .podcast : .book,
            size: size,
            height: isPodcast ? size : SpokenWordCoverLayout.height(forWidth: size),
            radius: radius
        )
        .bookCoverLayout(!isPodcast)
    }
}

/// 进度条:听完的显示满格和对勾。
struct TVSpokenWordProgressBar: View {
    let fraction: Double
    var finished = false

    var body: some View {
        HStack(spacing: 10) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TVColor.divider)
                    Capsule().fill(TVColor.spokenWordSpace)
                        .frame(width: geo.size.width * max(0, min(1, fraction)))
                }
            }
            .frame(height: 6)
            if finished {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(TVColor.spokenWordSpace)
            }
        }
    }
}

/// 书架上的一本书:封面、进度条、书名、作者与章节进度。
struct TVSpokenWordBookCard: View {
    let book: TVSpokenWordShelfItem
    let width: CGFloat
    var isPodcast = false
    /// 父视图的焦点绑定(见 `TVFocusButton`):从播放页回来时把焦点放回这张卡片。
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: action) {
                TVSpokenWordCover(book: book, size: width, isPodcast: isPodcast)
                    .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
            }
            .buttonStyle(.card)
            .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))

            VStack(alignment: .leading, spacing: 8) {
                if !isPodcast && (book.isInProgress || book.isFinished) {
                    TVSpokenWordProgressBar(fraction: book.fractionComplete, finished: book.isFinished)
                }
                Text(book.title).tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                Text(TVSpokenWordBooks.subtitle(book, isPodcast: isPodcast)).tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
            .padding(.top, 14).padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// 「在听」里的大卡:封面 + 书名、当前章节、剩余时长、进度和「继续」。
struct TVSpokenWordListeningCard: View {
    let book: TVSpokenWordShelfItem
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var action: () -> Void

    @Environment(TVStore.self) private var store

    /// 正在放这本书时写正在放的那一章(发出去的那一份名字,不跟着播放头重画),否则是接着听会从哪一章起。
    private var chapterTitle: String? {
        if store.currentSpokenWordBookID == book.id { return store.nowPlayingItemText.title }
        return book.resumeTitle
    }

    var body: some View {
        TVFocusButton(
            radius: TVRadius.card, scale: 1.03, lift: 0, action: action,
            focusBinding: focusBinding, focusID: focusID
        ) { focused in
            HStack(alignment: .center, spacing: 28) {
                TVSpokenWordCover(book: book, size: SpokenWordCoverLayout.width(forHeight: 220))
                VStack(alignment: .leading, spacing: 10) {
                    Text(book.title).tvFont(.sectionTitle)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(2)
                    if let chapter = chapterTitle, book.chapterCount > 1 {
                        Text(chapter).tvFont(.body)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                    } else if let author = book.author {
                        Text(author).tvFont(.body)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                    }
                    if let remaining = TVSpokenWordBooks.remaining(book) {
                        Text(remaining).tvFont(.caption)
                            .foregroundStyle(TVColor.textFaint)
                    }
                    Spacer(minLength: 0)
                    TVSpokenWordProgressBar(fraction: book.fractionComplete)
                    Label(String(localized: "spoken_word_continue"), systemImage: "play.fill")
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(focused ? TVColor.onBrand : TVColor.spokenWordSpace)
                        .padding(.horizontal, 20).padding(.vertical, 8)
                        .background(
                            focused ? AnyShapeStyle(TVColor.spokenWordSpace)
                                    : AnyShapeStyle(TVColor.spokenWordSpace.opacity(0.14)),
                            in: Capsule()
                        )
                }
                .frame(width: 420, height: 220, alignment: .leading)
            }
            .padding(22)
            .background(focused ? TVColor.surfaceStrong : TVColor.card,
                        in: RoundedRectangle(cornerRadius: TVRadius.card, style: .continuous))
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 书的详情(章节列表)

/// 章节只在详情打开时保留。读出新标签导致归书 id 变化时，按原章节找回。
struct TVSpokenWordBookDetailLoader: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let card: TVSpokenWordShelfItem
    let kind: TVSpokenWordShelfKind
    let openPlayer: () -> Void
    @State private var book: SpokenWordBook?

    var body: some View {
        let shelf = store.spokenWordShelf(kind)
        Group {
            if let book {
                TVSpokenWordBookDetailView(book: book, isLocalPodcast: kind == .localPodcasts, openPlayer: openPlayer)
            } else {
                ProgressView()
            }
        }
        .task(id: shelf.preparedInputs) {
            guard let loaded = await store.loadSpokenWordBook(card, kind: kind, previous: book) else {
                if !Task.isCancelled, book == nil { dismiss() }
                return
            }
            guard !Task.isCancelled else { return }
            book = loaded
        }
    }
}

/// 一本书的章节:从哪一章点下去就从哪一章播,整本书仍是队列。
///
/// 播客页里的本地节目(自己的文件标成播客)也用这一页,但按播客的样子排:默认日期新的在上,
/// 可换旧到新、文件顺序,手机上拖过顺序的这台电视不知道(排法记在各自设备上);
/// 可只看未播放/已播放;点一集从这一集放起,播完按收听先后接着放还没听完的。
struct TVSpokenWordBookDetailView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let book: SpokenWordBook
    var isLocalPodcast = false
    /// 开始播放时调用:播放页盖在这一页上,关掉后回到这里。
    var openPlayer: () -> Void = {}

    @FocusState private var focusedItemID: String?
    @State private var showsIntroOutro = false
    @State private var pagedModel = TVPagedSpokenWordDetailModel()
    @State private var storeChanges = 0

    private var bookID: String { book.id }
    private var pagedReference: ServerPagedBookReference? {
        ServerPagedBookReference.catalogOnlyReference(for: book)
    }

    private var podcastSettings: LocalPodcastShowSettings {
        LocalPodcastShowSettingsStore.shared.settings(for: bookID)
    }

    var body: some View {
        let isPodcast = isLocalPodcast
        let activeBook = pagedReference != nil ? pagedModel.projectedBook(fallback: book, storeRevision: storeChanges) : book
        let isUnloadedPaged = pagedReference != nil && pagedModel.loadedSongs.isEmpty
        let settings = podcastSettings
        let ordered = isUnloadedPaged ? [] : (isPodcast ? LocalPodcastEpisodeListPolicy.ordered(activeBook.items, settings: settings) : activeBook.items)
        let listed = isPodcast ? ordered.filter { settings.filter.includes($0) } : ordered
        let names = isPodcast ? nil : SpokenWordNaming.book(activeBook)
        let namer = isPodcast ? nil : store.spokenWordChapterNamer(for: activeBook)
        let palette = store.artworkColors(forSongID: book.items.first?.id ?? "")
        let displayTotalCount = pagedModel.totalCount > 0 ? pagedModel.totalCount : activeBook.chapterCount
        ZStack {
            TVAmbientBackdrop(
                tint: palette?.primary ?? TVColor.spokenWordSpace,
                tint2: palette?.secondary ?? TVColor.bgDeep,
                strength: 0.55
            )
            TVColor.bg.opacity(0.34).ignoresSafeArea()
            HStack(alignment: .top, spacing: 72) {
                VStack(alignment: .leading, spacing: 22) {
                    TVSpokenWordCover(book: book, size: 270, isPodcast: isPodcast)
                    Text(verbatim: names?.title ?? book.title)
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    let subtitle = TVSpokenWordBooks.subtitle(activeBook, isPodcast: isPodcast, author: names?.credit)
                    if !subtitle.isEmpty {
                        Text(subtitle).tvFont(.body).foregroundStyle(TVColor.textMuted)
                    }
                    if !isPodcast, let remaining = TVSpokenWordBooks.remaining(book) {
                        Text(remaining).tvFont(.caption).foregroundStyle(TVColor.textFaint)
                    }
                    if !isPodcast {
                        TVSpokenWordProgressBar(fraction: book.fractionComplete, finished: book.isFinished)
                            .frame(width: 320)
                    }
                    TVPillButton(
                        title: book.canContinue
                            ? String(localized: isPodcast ? "podcast_continue" : "spoken_word_continue")
                            : String(localized: isPodcast ? "podcast_play" : "spoken_word_start"),
                        systemImage: "play.fill",
                        style: .solid
                    ) {
                        play(activeBook, from: isPodcast ? nil : (pagedModel.resumeSongID ?? activeBook.resumeItemID), resume: !isPodcast)
                    }
                    .tvFocusedSpeculativeWarmStart { _ in (isPodcast ? listed.first?.id : activeBook.resumeItemID) ?? activeBook.items.first?.id }
                    if isPodcast {
                        podcastListControls(settings)
                    } else {
                        bookControls(activeBook)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 440, alignment: .leading)

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            TVEyebrow(text: isPodcast
                                ? String(format: String(localized: "podcast_episode_count %lld"), displayTotalCount)
                                : String(localized: "tv_spoken_word_chapters"))
                                .padding(.bottom, 6)
                            if !pagedModel.pageRanges.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12) {
                                        ForEach(pagedModel.pageRanges) { range in
                                            let selected = range.offset >= pagedModel.windowStartOffset
                                                && range.offset < max(pagedModel.windowStartOffset + 1, pagedModel.windowStartOffset + pagedModel.loadedSongs.count)
                                            TVPillButton(
                                                title: range.label, systemImage: "list.number",
                                                isSelected: selected
                                            ) {
                                                pagedModel.selectRange(range, store: store)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 6)
                                }
                                .focusSection()
                            }
                            if isUnloadedPaged && pagedModel.isLoadingInitial {
                                ProgressView()
                                    .frame(maxWidth: .infinity, minHeight: 240)
                            } else if isUnloadedPaged, let err = pagedModel.errorMessage {
                                VStack(spacing: 16) {
                                    Text(verbatim: err).tvFont(.body).foregroundStyle(TVColor.textMuted)
                                    TVPillButton(title: String(localized: "retry"), systemImage: "arrow.clockwise") {
                                        pagedModel.retry(store: store)
                                    }
                                }
                                .padding(.vertical, 40)
                            } else if isPodcast, listed.isEmpty {
                                Text(String(localized: "podcast_no_matching_episodes"))
                                    .tvFont(.body)
                                    .foregroundStyle(TVColor.textMuted)
                                    .padding(.vertical, 30)
                            }
                            TVPagedList(
                                listed, id: \.id, alignment: .leading, spacing: 10
                            ) { index, item, focusChanged in
                                let displayNumber = (pagedReference != nil ? pagedModel.windowStartOffset : 0) + index
                                chapterRow(
                                    item, index: displayNumber,
                                    title: namer?.name(
                                        of: item, number: displayNumber + 1, saved: store.library.generatedChapters(for: item.id)
                                    ).title ?? item.title,
                                    isResume: item.id == (pagedModel.resumeSongID ?? activeBook.resumeItemID),
                                    podcastEpisodes: isPodcast ? ordered : nil,
                                    order: settings.order,
                                    onFocusChanged: { focused in
                                        focusChanged(focused)
                                        if focused, pagedReference != nil {
                                            pagedModel.loadNextPageIfNeeded(focusedIndex: index, store: store)
                                        }
                                    },
                                    onRepeatChapter: isPodcast ? nil : {
                                        if let pagedReference, !pagedModel.loadedSongs.isEmpty {
                                            _ = store.playPagedSpokenWordWindow(
                                                reference: pagedReference,
                                                songs: pagedModel.loadedSongs,
                                                windowStartOffset: pagedModel.windowStartOffset,
                                                nextOffset: pagedModel.nextOffset,
                                                totalCount: pagedModel.totalCount,
                                                totalDuration: pagedModel.totalDuration,
                                                startingAt: item.id,
                                                resume: false
                                            )
                                        }
                                        if store.playSpokenWordBookRepeating(
                                            songIDs: activeBook.items.map(\.id),
                                            startingAt: item.id,
                                            bookID: book.id
                                        ) {
                                            openPlayer()
                                        }
                                    }
                                ) {
                                    play(activeBook, from: item.id)
                                }
                            }
                            if pagedModel.isLoadingMore {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 16)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 20)
                        .padding(.bottom, TVScrollEdgeFade.bottom)
                    }
                    .tvScrollEdgeFade()
                    .focusSection()
                }
            }
            .padding(.horizontal, 100)
            .padding(.vertical, 72)
        }
        .task(id: pagedReference) {
            if let pagedReference {
                pagedModel.prepareIfNeeded(for: pagedReference, store: store)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseSpokenWordDidChange)) { _ in
            storeChanges &+= 1
        }
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("tv.spokenWord.detail")
    }

    /// `podcastEpisodes`:本地节目时是排好的整份单集(长按「之前的都标为已播放」要用),书是 nil。
    @ViewBuilder
    private func chapterRow(
        _ item: SpokenWordBookItem,
        index: Int,
        title: String,
        isResume: Bool,
        podcastEpisodes: [SpokenWordBookItem]?,
        order: LocalPodcastEpisodeOrder,
        onFocusChanged: @escaping (Bool) -> Void,
        onRepeatChapter: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let isPodcast = podcastEpisodes != nil
        let isRepeating = !isPodcast && store.isRepeatingSpokenWordItem(id: item.id)
        let row = TVFocusButton(
            radius: 16, scale: 1.02, lift: 0, ring: false,
            action: action, onFocusChanged: onFocusChanged,
            focusBinding: $focusedItemID, focusID: item.id
        ) { focused in
            HStack(spacing: 22) {
                if isPodcast {
                    // 播客按日期排,序号没有意义:没听过的一集在这里亮一个点。
                    Circle()
                        .fill(TVColor.spokenWordSpace)
                        .frame(width: 12, height: 12)
                        .opacity(!item.isFinished && item.position == nil ? 1 : 0)
                        .frame(width: 56, alignment: .trailing)
                        .accessibilityHidden(item.isFinished || item.position != nil)
                        .accessibilityLabel(Text(String(localized: "podcast_filter_unplayed")))
                } else {
                    Text(verbatim: "\(index + 1)")
                        .tvFont(.caption, design: .monospaced)
                        .foregroundStyle(TVColor.textFaint)
                        .frame(width: 56, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 8) {
                    if isPodcast, let date = PodcastFormat.date(item.addedAt) {
                        Text(date)
                            .tvFont(.meta)
                            .foregroundStyle(TVColor.textFaint)
                    }
                    Text(verbatim: title).tvFont(.rowTitle)
                        .foregroundStyle(isPodcast && item.isFinished ? TVColor.textMuted : TVColor.text)
                        .lineLimit(1)
                    if item.isInProgress {
                        TVSpokenWordProgressBar(fraction: item.fractionComplete)
                            .frame(maxWidth: 360)
                    }
                }
                Spacer(minLength: 12)
                if isRepeating {
                    Image(systemName: "repeat.1")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(TVColor.spokenWordSpace)
                        .accessibilityLabel(Text(String(localized: "spoken_word_repeat_chapter")))
                }
                // 听完又在重听的一章仍是接着听的那一章。
                if isResume, !item.isFinished || item.position != nil {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(TVColor.spokenWordSpace)
                } else if item.isFinished {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(TVColor.spokenWordSpace)
                        .accessibilityLabel(Text(String(localized: "spoken_word_finished")))
                }
                if item.duration > 0 {
                    Text(TVFmt.time(item.duration))
                        .tvFont(.meta, design: .monospaced)
                        .foregroundStyle(TVColor.textFaint)
                }
            }
            .padding(.horizontal, 22)
            .frame(minHeight: 84)
            .background(focused ? TVColor.surfaceStrong : TVColor.card,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
            .tvSpeculativeWarmStart(songID: item.id, active: focused, dwellMilliseconds: 400)
        }
        if let podcastEpisodes {
            row.contextMenu {
                Button(item.isFinished
                    ? String(localized: "podcast_mark_unplayed")
                    : String(localized: "podcast_mark_played")) {
                    SpokenWordStore.shared.markFinished(!item.isFinished, songIDs: [item.id])
                }
                let earlier = LocalPodcastEpisodeListPolicy.earlierUnfinishedIDs(
                    than: item.id, in: podcastEpisodes, order: order
                )
                if !earlier.isEmpty {
                    Button(String(localized: "podcast_mark_older_played")) {
                        SpokenWordStore.shared.markFinished(true, songIDs: earlier)
                    }
                }
            }
        } else if let onRepeatChapter {
            row.contextMenu {
                Button {
                    onRepeatChapter()
                } label: {
                    Label(
                        String(localized: isRepeating
                            ? "spoken_word_repeat_chapter_stop"
                            : "spoken_word_repeat_chapter_play"),
                        systemImage: "repeat.1"
                    )
                }
            }
        } else {
            row
        }
    }

    /// 书的「跳过片头片尾」与章节顺序(#573)。章节顺序按一下换下一种,记在这台设备上;
    /// 电视上没有拖动排序,「自定义顺序」只在这台设备上存过时才轮到。
    private func bookControls(_ book: SpokenWordBook) -> some View {
        let skipButton = TVPillButton(title: String(localized: "spoken_word_skip_title"), systemImage: "forward.end") {
            showsIntroOutro = true
        }
        let chapterOrders = SpokenWordChapterOrderStore.shared
        let settings = chapterOrders.settings(for: book.id)
        let orders = SpokenWordChapterOrder.allCases.filter {
            $0 != .custom || settings.order == .custom || !settings.customOrder.isEmpty
        }
        let orderButton = TVPillButton(title: chapterOrderTitle(settings.order), systemImage: "arrow.up.arrow.down") {
            let next = orders[((orders.firstIndex(of: settings.order) ?? 0) + 1) % orders.count]
            chapterOrders.update(book.id) { $0.order = next }
        }
        // 左栏只有 440 宽:两颗并排放不下的语言里上下排。只有一章的书不给排。
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                skipButton
                if book.chapterCount > 1 { orderButton }
            }
            VStack(alignment: .leading, spacing: 16) {
                skipButton
                if book.chapterCount > 1 { orderButton }
            }
        }
        .tvFullScreenCover(isPresented: $showsIntroOutro) {
            if let song = book.items.first.flatMap({ store.library.song(id: $0.id) }) {
                TVSpokenWordIntroOutroPicker(bookID: book.id, song: song)
            }
        }
    }

    private func chapterOrderTitle(_ order: SpokenWordChapterOrder) -> String {
        switch order {
        case .standard: String(localized: "spoken_word_chapter_order_default")
        case .title: String(localized: "spoken_word_chapter_order_title")
        case .custom: String(localized: "spoken_word_chapter_order_custom")
        }
    }

    /// 本地节目的排法与筛选:按一下换下一种,和手机上记在各自设备上。
    private func podcastListControls(_ settings: LocalPodcastShowSettings) -> some View {
        let orders = LocalPodcastEpisodeOrder.allCases.filter {
            $0 != .custom || settings.order == .custom || !settings.customOrder.isEmpty
        }
        let filters = LocalPodcastEpisodeFilter.allCases
        let orderButton = TVPillButton(title: orderTitle(settings.order), systemImage: "arrow.up.arrow.down") {
            let next = orders[((orders.firstIndex(of: settings.order) ?? 0) + 1) % orders.count]
            LocalPodcastShowSettingsStore.shared.update(bookID) { $0.order = next }
        }
        let filterButton = TVPillButton(title: filterTitle(settings.filter), systemImage: "line.3.horizontal.decrease") {
            let next = filters[((filters.firstIndex(of: settings.filter) ?? 0) + 1) % filters.count]
            LocalPodcastShowSettingsStore.shared.update(bookID) { $0.filter = next }
        }
        // 左栏只有 440 宽:两颗并排放不下的语言里上下排。
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { orderButton; filterButton }
            VStack(alignment: .leading, spacing: 16) { orderButton; filterButton }
        }
    }

    private func orderTitle(_ order: LocalPodcastEpisodeOrder) -> String {
        switch order {
        case .newestFirst: String(localized: "podcast_order_newest")
        case .oldestFirst: String(localized: "podcast_order_oldest")
        case .fileOrder: String(localized: "podcast_order_file")
        case .fileOrderReversed: String(localized: "podcast_order_file_reversed")
        case .titleOrder: String(localized: "podcast_order_title")
        case .titleOrderReversed: String(localized: "podcast_order_title_reversed")
        case .custom: String(localized: "podcast_order_custom")
        }
    }

    private func filterTitle(_ filter: LocalPodcastEpisodeFilter) -> String {
        switch filter {
        case .all: String(localized: "podcast_filter_all")
        case .unplayed: String(localized: "podcast_filter_unplayed")
        case .played: String(localized: "podcast_played")
        }
    }

    private func play(_ activeBook: SpokenWordBook, from itemID: String?, resume: Bool = false) {
        if let pagedReference {
            if pagedModel.loadedSongs.isEmpty {
                Task { @MainActor in
                    if await store.resolveAndPlayPagedSpokenWordFromShelf(reference: pagedReference, resume: resume) {
                        openPlayer()
                    }
                }
                return
            }
            let songs: [Song]
            let startID: String?
            if isLocalPodcast {
                let ordered = LocalPodcastEpisodeListPolicy.ordered(activeBook.items, settings: podcastSettings)
                guard let first = itemID ?? LocalPodcastEpisodeListPolicy.startItemID(
                    in: ordered, resumeItemID: activeBook.resumeItemID, canContinue: activeBook.canContinue
                ) else { return }
                let ids = LocalPodcastEpisodeListPolicy
                    .continuation(from: first, in: ordered, order: podcastSettings.order)
                    .map(\.id)
                let byID = Dictionary(pagedModel.loadedSongs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                songs = ids.compactMap { byID[$0] }
                startID = first
            } else {
                songs = pagedModel.loadedSongs
                startID = itemID
            }
            guard store.playPagedSpokenWordWindow(
                reference: pagedReference,
                songs: songs,
                windowStartOffset: pagedModel.windowStartOffset,
                nextOffset: pagedModel.nextOffset,
                totalCount: pagedModel.totalCount,
                totalDuration: pagedModel.totalDuration,
                startingAt: startID,
                resume: resume
            ) else { return }
            openPlayer()
            return
        }
        let songIDs: [String]
        let startID: String?
        if isLocalPodcast {
            let ordered = LocalPodcastEpisodeListPolicy.ordered(activeBook.items, settings: podcastSettings)
            guard let first = itemID ?? LocalPodcastEpisodeListPolicy.startItemID(
                in: ordered, resumeItemID: activeBook.resumeItemID, canContinue: activeBook.canContinue
            ) else { return }
            songIDs = LocalPodcastEpisodeListPolicy
                .continuation(from: first, in: ordered, order: podcastSettings.order)
                .map(\.id)
            startID = first
        } else {
            songIDs = activeBook.items.map(\.id)
            startID = itemID
        }
        guard store.playSpokenWordBook(songIDs: songIDs, startingAt: startID, resume: resume) else { return }
        openPlayer()
    }
}
#endif
