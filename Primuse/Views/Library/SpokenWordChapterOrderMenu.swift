import PrimuseKit
import SwiftUI

/// 有声书详情页的「章节顺序」(#573):本来的顺序、按标题顺序,拖过一次后多一项「自定义顺序」;
/// 「调整章节顺序」进拖动排序。手机放在导航栏,Mac 放在页头那一排键里。
///
/// 只读 `SpokenWordChapterOrderStore`,不读环境对象:放在工具栏里的视图拿不到页面的环境。
/// 拖动排序的那一页由详情页自己弹(`reorder`),那边有曲库。
struct SpokenWordChapterOrderMenu: View {
    let book: SpokenWordBook
    let songs: [Song] // crash-pattern: allow library-array-property bounded chapters of a single audiobook
    @Binding var reorder: SpokenWordChapterReorderTarget?
    /// Mac 页头里画成只有图标的玻璃键,和旁边的分享键一样。
    var macControlLabel = false

    private var store: SpokenWordChapterOrderStore { .shared }

    var body: some View {
        if book.chapterCount > 1 {
            let settings = store.settings(for: book.id)
            Menu {
                Picker(selection: Binding(
                    get: { settings.order },
                    set: { order in store.update(book.id) { $0.order = order } }
                )) {
                    Text("spoken_word_chapter_order_default").tag(SpokenWordChapterOrder.standard)
                    Text("spoken_word_chapter_order_title").tag(SpokenWordChapterOrder.title)
                    // 拖过一次才有「自定义顺序」可选;没拖过就从下面那一项进去拖。
                    if settings.order == .custom || !settings.customOrder.isEmpty {
                        Text("spoken_word_chapter_order_custom").tag(SpokenWordChapterOrder.custom)
                    }
                } label: {
                    Text("spoken_word_chapter_order")
                }
                .pickerStyle(.inline)
                Button {
                    reorder = SpokenWordChapterReorderTarget(book: book, songs: songs)
                } label: {
                    Label("spoken_word_reorder_chapters", systemImage: "hand.draw")
                }
                .disabled(songs.isEmpty)
            } label: {
                #if os(macOS)
                if macControlLabel {
                    Image(systemName: "arrow.up.arrow.down")
                        .macControlChrome(.glass, iconOnly: true)
                } else {
                    Label("spoken_word_chapter_order", systemImage: "arrow.up.arrow.down")
                }
                #else
                Label("spoken_word_chapter_order", systemImage: "arrow.up.arrow.down")
                #endif
            }
            .modifier(SpokenWordChapterOrderMenuStyle(isMacControl: macControlLabel))
            .help(Text("spoken_word_chapter_order"))
            .accessibilityLabel(Text("spoken_word_chapter_order"))
            .accessibilityValue(Text(Self.titleKey(settings.order)))
            .accessibilityIdentifier("spokenWord.chapterOrder." + book.id)
        }
    }

    static func titleKey(_ order: SpokenWordChapterOrder) -> LocalizedStringKey {
        switch order {
        case .standard: "spoken_word_chapter_order_default"
        case .title: "spoken_word_chapter_order_title"
        case .custom: "spoken_word_chapter_order_custom"
        }
    }
}

/// Mac 页头里的菜单键不要系统的边框和下拉箭头,外观由 label 画;别处用系统的菜单键。
private struct SpokenWordChapterOrderMenuStyle: ViewModifier {
    let isMacControl: Bool

    func body(content: Content) -> some View {
        #if os(macOS)
        if isMacControl {
            content.macControlMenuStyle()
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// 要拖动排序的那本书:章节按此刻的顺序排好。
struct SpokenWordChapterReorderTarget: Identifiable {
    let bookID: String
    let title: String
    let chapterIDs: [String]
    /// 只给排序页显示、拖动用,存下来的只有 id:标题换成了书页上的章节名,曲库里的不动。
    let songs: [Song] // crash-pattern: allow library-array-property bounded chapters of a single audiobook being reordered

    var id: String { bookID }

    @MainActor
    init(book: SpokenWordBook, songs: [Song], library: MusicLibrary? = nil) {
        let library = library ?? AppServices.shared.musicLibrary
        bookID = book.id
        chapterIDs = book.items.map(\.id)
        title = SpokenWordBookSupport.title(of: book)
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = SpokenWordNaming.chapters(of: book, saved: { library.generatedChapters(for: $0) })
        self.songs = zip(book.items, names).compactMap { item, name in
            guard var song = byID[item.id] else { return nil }
            song.title = name.line
            return song
        }
    }
}

/// 拖动调整一本书的章节顺序,和播客节目调单集顺序同一个排序页。拖完存成这本书的「自定义顺序」。
struct SpokenWordChapterReorderSheet: View {
    let target: SpokenWordChapterReorderTarget

    var body: some View {
        PlaylistReorderSheet(
            name: target.title,
            countLabel: String(format: String(localized: "spoken_word_chapter_count %lld"), target.songs.count),
            hintKey: "spoken_word_reorder_hint",
            songs: target.songs
        ) { songs in
            guard let order = SpokenWordChapterOrderPolicy.mergingDraft(
                songs.map(\.id), visible: target.songs.map(\.id), all: target.chapterIDs
            ) else { return }
            SpokenWordChapterOrderStore.shared.saveCustomOrder(order, for: target.bookID)
        }
    }
}

#if os(iOS)
extension View {
    /// 手机上有声书详情页导航栏右上角:章节顺序(不止一章时)与分享。拖动排序页和分享页由详情页弹。
    func spokenWordBookToolbar(
        _ book: SpokenWordBook,
        songs: [Song],
        share: Binding<ListeningShareSelection?>,
        reorder: Binding<SpokenWordChapterReorderTarget?>
    ) -> some View {
        toolbar {
            if book.chapterCount > 1 {
                ToolbarItem(placement: .primaryAction) {
                    SpokenWordChapterOrderMenu(book: book, songs: songs, reorder: reorder)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button(ListeningShareText.string("share"), systemImage: "square.and.arrow.up") {
                    share.wrappedValue = .init(title: book.title, bookSongs: songs)
                }
                .disabled(songs.isEmpty)
                .accessibilityIdentifier("spokenWord.book.share")
            }
        }
    }
}
#endif
