import PrimuseKit
import SwiftUI

/// 只摘取展示需要的片段，编辑器始终打开完整原文。
enum HomeEditorialCopy {
    static func excerpt(_ source: String?, title: String) -> String? {
        guard let source else { return nil }
        let line = source.prefix(512).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty, line != title else { return nil }
        return line
    }

    static func excerpt(for smart: SmartPlaylist) -> String? {
        let description = smart.displayDescription
        if let text = excerpt(description, title: smart.name) { return text }
        // 新建 AI 歌单默认用提示词当名称。只印一次，下面排选中的曲名。
        guard smart.descriptionText == nil, !description.isEmpty, let config = smart.aiConfiguration else { return nil }
        let tracks = config.selections.prefix(3).map { $0.identity.title }.joined(separator: "  ·  ")
        return excerpt(tracks, title: smart.name)
    }

    @MainActor
    static func excerpt(for subject: LibraryInsightSubject, library: MusicLibrary, title: String) -> String? {
        guard let record = LibraryInsightStore.shared.record(for: subject, in: library),
              let text = excerpt(record.summary, title: title) else { return nil }
        if let source = record.importedFrom, !source.isEmpty { return source + " · " + text }
        return text
    }
}

struct HomeEditorialCard<Artwork: View>: View {
    let title: String
    let detail: String
    let excerpt: String
    let tint: Color
    let side: CGFloat
    @ViewBuilder let artwork: (CGFloat) -> Artwork
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var stacked: Bool { typeSize.isAccessibilitySize }
    private var small: Bool { side < 140 }
    #if os(tvOS)
    private var inset: CGFloat { 24 }
    private var titleFont: Font { .system(size: 36, weight: .bold, design: .serif) }
    private var detailFont: Font { .system(size: 21, weight: .semibold, design: .rounded) }
    private var copyFont: Font { .system(size: 25, weight: .medium) }
    #else
    private var inset: CGFloat { small ? 12 : 16 }
    private var titleFont: Font { .system(small ? .title3 : .title, design: .serif, weight: .bold) }
    private var detailFont: Font { .system(.caption, design: .rounded, weight: .semibold) }
    private var copyFont: Font { .system(small ? .caption : .subheadline, weight: .medium) }
    #endif

    var body: some View {
        let paper = scheme == .dark ? Color(white: 0.09) : Color(white: 0.99)
        let size = side * 0.72
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: inset))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: inset))
        VStack(alignment: .leading, spacing: inset * 0.7) {
            layout {
                VStack(alignment: .leading, spacing: 7) {
                    if !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(detailFont)
                            .tracking(0.45)
                            .foregroundStyle(.primary.opacity(0.78))
                            .lineLimit(1)
                    }
                    Capsule().fill(.primary.opacity(0.6)).frame(width: 28, height: 2)
                        .accessibilityHidden(true)
                    Text(verbatim: title)
                        .font(titleFont)
                        .lineLimit(stacked ? 3 : 2)
                        .minimumScaleFactor(0.82)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                artwork(size)
                    .shadow(color: .black.opacity(0.16), radius: 6, y: 3)
                    .accessibilityHidden(true)
            }
            Text(verbatim: excerpt)
                .font(copyFont)
                .foregroundStyle(.primary.opacity(0.88))
                .lineSpacing(2)
                .lineLimit(stacked ? 3 : 2, reservesSpace: true)
        }
        .foregroundStyle(.primary)
        .multilineTextAlignment(.leading)
        .padding(inset)
        .frame(width: side * 2, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            let shape = RoundedRectangle(cornerRadius: inset + 4, style: .continuous)
            shape.fill(paper)
                .overlay(shape.fill(LinearGradient(
                    colors: [tint.opacity(0.11), tint.opacity(scheme == .dark ? 0.42 : 0.28)],
                    startPoint: .bottomLeading, endPoint: .topTrailing
                )))
                .overlay(shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

#if os(iOS) || os(macOS)
struct HomeEditorialHint: View {
    var body: some View {
        Text(HomeFreeformText.string("home_editorial_hint"))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension HomeFreeformSectionStyleRenderer {
    var editorialView: some View { HomeEditorialShelf(renderer: self) }
}

private struct HomeEditorialShelf: View {
    let renderer: HomeFreeformSectionStyleRenderer
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sources: SourcesStore?
    @State private var editing: Editor?

    private enum Editor: Identifiable {
        case playlist(HomePlaylistEntry)
        case insight(LibraryInsightSubject)

        var id: String {
            switch self {
            case .playlist(let entry): entry.id
            case .insight(let subject): subject.recordID()
            }
        }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // 一行最多 20 张。混排时以最高的卡片为准，首张普通封面不能决定大字号图文卡的高度。
            HStack(alignment: .top, spacing: 14) {
                ForEach(renderer.resolved.items) { item in tile(item) }
            }
            .padding(.horizontal, renderer.horizontalInset)
        }
        .sheet(item: $editing) { editor in
            switch editor {
            case .playlist(let entry):
                PlaylistDescriptionEditor(entry: entry)
            case .insight(let subject):
                LibraryInsightEditorSheet(subject: subject, details: { subject },
                    record: LibraryInsightStore.shared.record(for: subject, in: library), onSaved: {})
            }
        }
    }

    private func tile(_ item: HomeFreeformCardItem) -> some View {
        let (excerpt, editor) = contents(item)
        let side = renderer.carouselCardWidth
        return PMScrollingButton {
            renderer.onActivateItem(item)
        } label: {
            if let excerpt {
                let color = item.tintHex ?? renderer.block.tintHex ?? HomeFreeformLibrarySuggestionPolicy.tintHex(for: item.title)
                HomeEditorialCard(title: item.title, detail: item.subtitle, excerpt: excerpt,
                                  tint: Color(freeformHex: color) ?? .accentColor, side: side) { size in
                    HomeFreeformArtworkThumb(item: item, size: size, cornerRadius: 9)
                }
            } else {
                renderer.squareCoverCard(item, width: side)
            }
        }
        .contextMenu {
            if let editor {
                Button { editing = editor } label: {
                    Label("library_insight_editor_summary", systemImage: "square.and.pencil")
                }
            }
            renderer.itemContextMenu(item)
        }
        .accessibilityIdentifier("home.freeform.item.\(item.id)")
    }

    private func contents(_ item: HomeFreeformCardItem) -> (String?, Editor?) {
        let subject: LibraryInsightSubject
        switch item.payload {
        case .album(let album):
            let artist = album.artistName ?? ""
            subject = .album(title: album.title, artist: artist == String(localized: "unknown_artist") ? "" : artist,
                             year: album.year, genres: [album.genre].compactMap { $0 }, tracks: item.coverSongs.map(\.title))
        case .artist(let artist):
            subject = .artist(name: artist.name, genres: [], albums: [], tracks: [])
        case .playlist(let playlist, _):
            let current = library.playlist(id: playlist.id) ?? playlist
            let editable = sources.map { PlaylistDescriptionService.canEdit(current, sourcesStore: $0) } ?? false
            return (HomeEditorialCopy.excerpt(current.descriptionText, title: item.title),
                    editable ? .playlist(.playlist(current)) : nil)
        case .smartPlaylist(let smart, _):
            let current = library.allSmartPlaylists.first { $0.id == smart.id && !$0.isDeleted } ?? smart
            return (HomeEditorialCopy.excerpt(for: current), .playlist(.smart(current)))
        default: return (nil, nil)
        }
        return (HomeEditorialCopy.excerpt(for: subject, library: library, title: item.title),
                LibraryInsightStore.isIntroducible(subject) ? .insight(subject) : nil)
    }
}
#endif
