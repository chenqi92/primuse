import PrimuseKit
import SwiftUI

/// 简介里要显示的那本书。
struct SpokenWordBookIntroTarget: Identifiable {
    let book: SpokenWordBook
    /// 这本书的章节，按书里的先后：封面、简介文件和内嵌简介看第一章，注释看前几章。
    let songs: [Song] // crash-pattern: allow library-array-property chapters of one audiobook, capped at SpokenWordBookIntroText.maximumChapterComments by the caller
    var id: String { book.id }

    /// 正在放的这本书；放的不是有声书（播客、音乐）时为 nil。
    @MainActor static func current(in player: AudioPlayerService) -> SpokenWordBookIntroTarget? {
        guard player.currentItemIsAudiobook, let book = player.currentSpokenWordBook else { return nil }
        let ids = Set(player.currentBookItemIDs)
        var songs: [Song] = []
        for entry in player.queueEntries where ids.contains(entry.song.id) {
            songs.append(entry.song)
            if songs.count >= SpokenWordBookIntroText.maximumChapterComments { break }
        }
        if songs.isEmpty, let current = player.currentSong { songs = [current] }
        return SpokenWordBookIntroTarget(book: book, songs: songs)
    }
}

enum SpokenWordBookPresentationResolver {
    static func header(
        for book: SpokenWordBook,
        songs: [Song],
        metadata: SpokenWordBookMetadata?
    ) -> SpokenWordBookHeaderPresentation {
        let sample = songs.prefix(8)
        return SpokenWordBookHeaderPresentation.make(
            bookTitle: SpokenWordNaming.fullTitle(of: book),
            bookAuthor: book.author,
            names: SpokenWordNaming.book(book, metadata: metadata),
            songYears: sample.map(\.year),
            songGenres: sample.map(\.genre),
            metadata: metadata
        )
    }

    @MainActor
    static func shelfHeader(for book: SpokenWordBook, coverSong: Song? = nil) -> SpokenWordBookHeaderPresentation {
        let known = SpokenWordBookIntroLoader.rememberedMetadata(bookID: book.id) ?? nil
        return SpokenWordBookHeaderPresentation.make(
            bookTitle: SpokenWordNaming.fullTitle(of: book),
            bookAuthor: book.author,
            names: SpokenWordNaming.book(book, metadata: known),
            songYears: coverSong.map { [$0.year] } ?? [],
            songGenres: coverSong.map { [$0.genre] } ?? [],
            metadata: known
        )
    }
}

/// 书详情页操作栏下方的两行无标签简介摘要：没有简介时不占位，点按展开完整导读面板。
struct SpokenWordBookIntroTeaser: View {
    let book: SpokenWordBook
    let songs: [Song] // crash-pattern: allow library-array-property bounded chapters of a single displayed audiobook
    let intro: String?

    @State private var presented: SpokenWordBookIntroTarget?

    var body: some View {
        if let teaser = SpokenWordBookIntroText.teaser(from: intro) {
            Button {
                let chapters = Array(songs.prefix(SpokenWordBookIntroText.maximumChapterComments))
                presented = SpokenWordBookIntroTarget(book: book, songs: chapters)
            } label: {
                Text(verbatim: teaser)
                    #if os(macOS)
                    .font(.system(size: 13))
                    .foregroundStyle(PMColor.textMuted)
                    #else
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    #endif
                    .lineSpacing(3)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: 620, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("spoken_word_book_intro"))
            .accessibilityIdentifier("spokenWord.book.introTeaser")
            .sheet(item: $presented) { target in
                SpokenWordBookIntroSheet(target: target)
            }
        }
    }
}

/// 点书封或简介摘要打开的导读面板：书封、书名、副标题、双署名、年份类型与总时长，下面是分段排版的简介。
/// 播放页里打开时底下还有「文字稿」「前往这本书」两颗键。
struct SpokenWordBookIntroSheet: View {
    let target: SpokenWordBookIntroTarget
    var onOpenText: (@MainActor () -> Void)?
    var onOpenBook: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var metadata: SpokenWordBookMetadata?
    @State private var isLoading: Bool

    init(
        target: SpokenWordBookIntroTarget,
        onOpenText: (@MainActor () -> Void)? = nil,
        onOpenBook: (@MainActor () -> Void)? = nil
    ) {
        self.target = target
        self.onOpenText = onOpenText
        self.onOpenBook = onOpenBook
        // 这次运行里找过的直接显示，不先闪一下转圈。
        let known = SpokenWordBookIntroLoader.rememberedMetadata(bookID: target.id)
        _metadata = State(initialValue: known ?? nil)
        _isLoading = State(initialValue: known == nil)
    }

    private var headerInfo: SpokenWordBookHeaderPresentation {
        SpokenWordBookPresentationResolver.header(for: target.book, songs: target.songs, metadata: metadata)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    Divider()
                    introSection
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if onOpenText != nil || onOpenBook != nil {
                actions
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
        }
        .tint(ListeningSpace.spokenWord.tint)
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 340, idealHeight: 560)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .task(id: target.id) {
            guard isLoading else { return }
            metadata = await SpokenWordBookIntroLoader.loadMetadata(bookID: target.id, songs: target.songs)
            isLoading = false
        }
        .accessibilityIdentifier("spokenWord.book.intro")
    }

    private var header: some View {
        let info = headerInfo
        return HStack(alignment: .top, spacing: 14) {
            SpokenWordBookCover(song: target.songs.first, width: 88, cornerRadius: 6, decodeSize: 176)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: info.displayTitle)
                    .font(.headline)
                    .lineLimit(3)
                if let subtitle = info.subtitle {
                    Text(verbatim: subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let creditLine = info.creditLine {
                    Text(verbatim: creditLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(verbatim: info.factLine(bookSummary: SpokenWordBookSupport.summary(target.book)))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(Text("close"))
        }
    }

    @ViewBuilder
    private var introSection: some View {
        if let intro = metadata?.intro {
            let blocks = SpokenWordBookIntroText.blocks(from: intro)
            let tags = headerInfo.cleanTags
            VStack(alignment: .leading, spacing: 0) {
                if !tags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tags, id: \.self) { tag in
                                Text(verbatim: tag)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.secondary.opacity(0.10), in: Capsule())
                            }
                        }
                    }
                    .padding(.bottom, 14)
                }
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    let previous = index > 0 ? blocks[index - 1] : nil
                    switch block {
                    case .sectionHeading(let heading):
                        Text(verbatim: heading)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.top, index == 0 ? 0 : 18)
                    case .itemHeading(let heading):
                        Text(verbatim: heading)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.top, index == 0 ? 0 : (isHeading(previous) ? 8 : 14))
                    case .paragraph(let text):
                        Text(verbatim: text)
                            .font(.body)
                            .lineSpacing(4)
                            .foregroundStyle(.primary)
                            .padding(.top, index == 0 ? 0 : (isHeading(previous) ? 4 : 11))
                    }
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("spoken_word_book_intro_empty")
                    .font(.subheadline.weight(.semibold))
                Text("spoken_word_book_intro_empty_hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func isHeading(_ block: SpokenWordBookIntroText.IntroBlock?) -> Bool {
        switch block {
        case .sectionHeading, .itemHeading: true
        case .paragraph, nil: false
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if let onOpenText {
                Button { onOpenText() } label: {
                    Label("spoken_word_text_tab", systemImage: "text.quote")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("spokenWord.book.intro.text")
            }
            if let onOpenBook {
                Button { onOpenBook() } label: {
                    Label("spoken_word_go_to_book", systemImage: "books.vertical")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("spokenWord.book.intro.book")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

/// 有声书书封的点按：弹出简介。放的不是有声书时照旧做 `fallback`（播放页里是翻到文字稿），没有
/// `fallback` 就不响应。简介里点「文字稿」「前往这本书」时先收起简介、收好了再去，免得书封所在的
/// 版面一边换页一边收面板。
struct SpokenWordBookIntroTap: ViewModifier {
    let isBook: Bool
    let makeTarget: @MainActor () -> SpokenWordBookIntroTarget?
    var fallback: (@MainActor () -> Void)?
    var fallbackHint: LocalizedStringKey?
    var openText: (@MainActor () -> Void)?
    var openBook: (@MainActor () -> Void)?

    @State private var presented: SpokenWordBookIntroTarget?
    @State private var afterDismiss: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        content
            .if(isBook || fallback != nil) { tappable in
                tappable
                    .onTapGesture {
                        if isBook, let target = makeTarget() {
                            presented = target
                        } else {
                            fallback?()
                        }
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(Text(isBook ? "spoken_word_book_intro" : (fallbackHint ?? "")))
            }
            .sheet(item: $presented, onDismiss: runAfterDismiss) { target in
                SpokenWordBookIntroSheet(
                    target: target,
                    onOpenText: openText.map(afterClosing),
                    onOpenBook: openBook.map(afterClosing)
                )
            }
    }

    private func afterClosing(_ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        {
            afterDismiss = action
            presented = nil
        }
    }

    private func runAfterDismiss() {
        let action = afterDismiss
        afterDismiss = nil
        action?()
    }
}

extension SpokenWordBookIntroTap {
    /// 播放页的书封：有声书弹简介，播客照旧 `fallback`（翻到文字稿）。
    @MainActor static func player(
        _ player: AudioPlayerService,
        fallback: @escaping @MainActor () -> Void,
        openBook: @escaping @MainActor () -> Void,
        openText: @escaping @MainActor () -> Void
    ) -> SpokenWordBookIntroTap {
        SpokenWordBookIntroTap(
            isBook: player.currentItemIsAudiobook,
            makeTarget: { SpokenWordBookIntroTarget.current(in: player) },
            fallback: fallback,
            fallbackHint: "spoken_word_text_tab",
            openText: openText,
            openBook: openBook
        )
    }

    /// 书的详情页：点书封弹简介。
    static func book(_ book: SpokenWordBook, songs: [Song], isEnabled: Bool) -> SpokenWordBookIntroTap {
        let chapters = Array(songs.prefix(SpokenWordBookIntroText.maximumChapterComments))
        return SpokenWordBookIntroTap(isBook: isEnabled, makeTarget: { SpokenWordBookIntroTarget(book: book, songs: chapters) })
    }
}

extension View {
    /// 书的详情页书封：点一下弹简介（见 `SpokenWordBookIntroTap`）。
    func spokenWordBookIntroOnTap(_ book: SpokenWordBook, songs: [Song], isEnabled: Bool = true) -> some View {
        modifier(SpokenWordBookIntroTap.book(book, songs: songs, isEnabled: isEnabled))
    }
}
