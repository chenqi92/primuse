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

/// 点书封打开的简介：书封、书名、作者、进度与总时长，下面是简介（找法见 `SpokenWordBookIntroLoader`）。
/// 播放页里打开时底下还有「文字稿」「前往这本书」两颗键。
struct SpokenWordBookIntroSheet: View {
    let target: SpokenWordBookIntroTarget
    var onOpenText: (@MainActor () -> Void)?
    var onOpenBook: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var intro: String?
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
        let known = SpokenWordBookIntroLoader.remembered(bookID: target.id)
        _intro = State(initialValue: known ?? nil)
        _isLoading = State(initialValue: known == nil)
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
        .frame(minWidth: 420, idealWidth: 480, minHeight: 320, idealHeight: 520)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .task(id: target.id) {
            guard isLoading else { return }
            intro = await SpokenWordBookIntroLoader.load(bookID: target.id, songs: target.songs)
            isLoading = false
        }
        .accessibilityIdentifier("spokenWord.book.intro")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            SpokenWordBookCover(song: target.songs.first, width: 88, cornerRadius: 6, decodeSize: 176)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: target.book.title)
                    .font(.headline)
                    .lineLimit(3)
                if let author = target.book.author, !author.isEmpty {
                    Text(verbatim: author)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(verbatim: SpokenWordBookSupport.summary(target.book))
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

    private var introSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("spoken_word_book_intro")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            if let intro {
                Text(verbatim: intro)
                    .font(.body)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                Text("spoken_word_book_intro_empty")
                    .font(.subheadline.weight(.semibold))
                Text("spoken_word_book_intro_empty_hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
