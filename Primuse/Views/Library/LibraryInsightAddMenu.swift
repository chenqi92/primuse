import SwiftUI
import PrimuseKit

/// Presentation belongs to the detail page so dismissing its menu keeps the editor and consent sheet alive.
@MainActor
struct LibraryInsightAddition: DynamicProperty {
    @Environment(MusicIntelligenceService.self) private var intelligence
    #if os(tvOS)
    @Environment(TVStore.self) private var tvStore
    private var library: MusicLibrary { tvStore.library }
    #else
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    #endif
    @State private var isEditing = false
    @State private var consent: BuiltInAIConsentRequest?

    func menu(
        for subject: LibraryInsightSubject, details: @escaping () -> LibraryInsightSubject,
        songs: @escaping () -> [Song] = { [] }
    ) -> LibraryInsightAddMenu {
        let store = LibraryInsightStore.shared
        guard LibraryInsightStore.isIntroducible(subject), !store.isGenerating(subject),
              store.record(for: subject, in: library)?.hasContent != true else { return .init(items: []) }

        #if os(tvOS)
        let generate: () -> Void = { Task { await store.generate(details(), library: library, intelligence: intelligence) } }
        let fetchLastFm: () -> Void = { Task { await store.fetchLastFm(subject, library: library) } }
        let fetchWikipedia: () -> Void = { Task { await store.fetchWikipedia(subject, library: library) } }
        let fetchAppleMusic: () -> Void = { Task { await store.fetchAppleMusic(subject, library: library) } }
        let offersAppleMusic = subject.kind == .artist
        #else
        let actions = insightActions(for: subject, details: details, songs: songs)
        let generate = actions.generate
        let fetchLastFm = actions.fetchLastFm
        let fetchWikipedia = actions.fetchWikipedia
        let fetchAppleMusic = actions.fetchAppleMusic
        let offersAppleMusic = LibraryInsightStore.isIntroducible(.artist(name: subject.artistName, genres: [], albums: [], tracks: []))
        #endif

        var items: [LibraryInsightAddMenu.Item] = []
        if intelligence.isLibraryInsightAvailable || intelligence.libraryInsightNeedsRemoteConsent || intelligence.shouldExposeRemoteConfiguration {
            items.append(.init(title: "library_insight_generate", icon: "sparkles") {
                if intelligence.needsBuiltInConsent(for: .libraryInsight) {
                    consent = BuiltInAIConsentRequest { generate() }
                } else {
                    generate()
                }
            })
        }
        items.append(.init(title: "library_insight_lastfm_fetch", icon: "arrow.down.circle", action: fetchLastFm))
        items.append(.init(title: "library_insight_wikipedia_fetch", icon: "book.closed", action: fetchWikipedia))
        if offersAppleMusic {
            items.append(.init(title: "library_insight_apple_music_fetch", icon: "applelogo", action: fetchAppleMusic))
        }
        items.append(.init(title: "library_insight_write_own", icon: "pencil") { isEditing = true })
        return LibraryInsightAddMenu(items: items)
    }

    func presentation(
        for subject: LibraryInsightSubject, details: @escaping () -> LibraryInsightSubject,
        songs: @escaping () -> [Song] = { [] }
    ) -> some View {
        Color.clear
            #if os(tvOS)
            .tvFullScreenCover(isPresented: $isEditing) {
                TVLibraryInsightEditor(subject: subject, record: LibraryInsightStore.shared.record(for: subject, in: library), library: library)
            }
            #else
            .task(id: LibraryInsightWriteback.importTaskKey(for: subject, store: .shared, songs: songs())) {
                guard LibraryInsightStore.isIntroducible(subject), !songs().isEmpty else { return }
                await insightActions(for: subject, details: details, songs: songs).importIfAvailable()
            }
            .sheet(isPresented: $isEditing) {
                LibraryInsightEditorSheet(subject: subject, details: details, record: LibraryInsightStore.shared.record(for: subject, in: library)) {
                    insightActions(for: subject, details: details, songs: songs).writeBack()
                }
            }
            #endif
            .builtInAIConsentSheet($consent)
    }

    #if !os(tvOS)
    private func insightActions(
        for subject: LibraryInsightSubject, details: @escaping () -> LibraryInsightSubject, songs: @escaping () -> [Song]
    ) -> LibraryInsightActions {
        LibraryInsightActions(subject: subject, details: details, songs: songs, library: library,
                              intelligence: intelligence, sourceManager: sourceManager, sourcesStore: sourcesStore)
    }
    #endif
}

#if !os(tvOS)
extension AlbumDetailView {
    /// 「关于这张专辑」的身份:只看专辑名和专辑艺人。
    var insightIdentity: LibraryInsightSubject {
        .album(title: album.title, artist: insightArtistName, year: album.year, genres: [], tracks: [])
    }

    var addIntroMenu: LibraryInsightAddMenu {
        introAddition.menu(for: insightIdentity, details: insightDetails, songs: { songs })
    }

    var insightArtistName: String {
        let name = album.artistName ?? ""
        return name == String(localized: "unknown_artist") ? "" : name
    }
}

extension ArtistDetailView {
    /// 「关于这位艺人」的身份:只看艺人名。
    var insightIdentity: LibraryInsightSubject {
        .artist(name: artist.name, genres: [], albums: [], tracks: [])
    }

    var addIntroMenu: LibraryInsightAddMenu {
        introAddition.menu(for: insightIdentity, details: insightDetails, songs: { songs })
    }
}
#endif

struct LibraryInsightAddMenu: View {
    struct Item {
        let title: LocalizedStringResource
        let icon: String
        let action: () -> Void
    }

    let items: [Item]
    #if os(macOS)
    @Environment(\.dismiss) private var dismissPopover
    #endif

    var body: some View {
        if !items.isEmpty {
            Menu {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    Button(item.title, systemImage: item.icon) {
                        #if os(tvOS)
                        TVModalHandoff.afterFocusSettles(item.action)
                        #else
                        #if os(macOS)
                        dismissPopover()
                        #endif
                        item.action()
                        #endif
                    }
                }
            } label: {
                Label("library_insight_add", systemImage: "text.badge.plus")
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .font(.system(size: 12.5))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            #endif
        }
    }
}
