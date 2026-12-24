import SwiftUI
import PrimuseKit
#if !os(tvOS)
import PhotosUI
import UniformTypeIdentifiers
#endif

struct ArtistSelectionSongArt: View {
    let song: Song
    let size: CGFloat

    var body: some View {
        #if os(tvOS)
        TVArtworkView(coverKey: song.albumID ?? song.id, artist: song.artistName ?? "", album: song.albumTitle ?? "",
                      songID: song.id, coverRef: song.coverArtFileName, tint: TVColor.brand, tint2: .black,
                      glyph: "♪", size: size, radius: 8)
        #else
        CachedArtworkView(coverRef: song.coverArtFileName, songID: song.id, size: size, cornerRadius: 6,
                          sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat)
        #endif
    }
}

struct ArtistSelectionPlaylistArt: View {
    let playlist: Playlist
    let size: CGFloat
    #if os(tvOS)
    @Environment(TVStore.self) private var store
    #endif

    var body: some View {
        #if os(tvOS)
        if let mapped = store.normalPlaylists.first(where: { $0.id == playlist.id }) {
            TVPlaylistArtworkView(playlist: mapped, size: size, height: size)
        }
        #else
        PlaylistArtworkView(playlist: playlist, size: size)
        #endif
    }
}

private struct ArtistSelectionImage: View {
    let data: Data
    let size: CGFloat

    var body: some View {
        #if os(macOS)
        if let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFill().frame(width: size, height: size).clipped()
        }
        #else
        if let image = UIImage(data: data) {
            Image(uiImage: image).resizable().scaledToFill().frame(width: size, height: size).clipped()
        }
        #endif
    }
}

struct ArtistSelectionCoverPreview: View {
    let draft: ArtistSelectionDraft
    let library: MusicLibrary
    #if os(tvOS)
    private let size: CGFloat = 256
    #else
    private let size = ArtistSelectionLayout.thumbnail * 1.75
    #endif

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            switch draft.cover {
            case .image(let data):
                ArtistSelectionImage(data: data, size: size)
            case .unchanged where draft.original != nil:
                if let playlist = draft.original { ArtistSelectionPlaylistArt(playlist: playlist, size: size) }
            default:
                if let id = draft.ids.first, let song = library.visibleSong(id: id) {
                    ArtistSelectionSongArt(song: song, size: size)
                } else {
                    Image(systemName: "music.note.list").font(.title2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "photo.badge.plus")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.7), in: Circle())
                .padding(3)
        }
    }
}

struct ArtistSelectionCoverPicker: View {
    let library: MusicLibrary
    let choose: (ArtistSelectionDraft.Cover) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var failed = false
    @State private var search = ""
    @State private var job: Task<Void, Never>?
    #if os(tvOS)
    @Environment(TVStore.self) private var store
    #else
    @Environment(SourceManager.self) private var sourceManager
    @State private var photo: PhotosPickerItem?
    @State private var importing = false
    #endif

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Button("cancel") { dismiss() }
                Spacer()
                Text("artwork_editor_title").font(.headline)
                Spacer()
                Button("artwork_mode_automatic") { choose(.automatic) }
            }
            .padding(.horizontal)
            #if !os(tvOS)
            HStack(spacing: 20) {
                PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                    Label("artwork_choose_photo", systemImage: "photo")
                }
                Button { importing = true } label: {
                    Label("artwork_choose_image_file", systemImage: "folder")
                }
            }
            .padding(.horizontal)
            .onChange(of: photo) { _, item in
                guard let item else { return }
                load { try? await item.loadTransferable(type: Data.self) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                load {
                    await Task.detached(priority: .userInitiated) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try? Data(contentsOf: url, options: .mappedIfSafe)
                    }.value
                }
            }
            #endif
            ArtistSelectionSavedImages(library: library) { source in
                load { await Task.detached(priority: .userInitiated) { source.read() }.value }
            }
            ArtistSelectionSongBrowser(library: library, artistID: nil, search: $search) { song in
                load { await coverData(for: song) }
            }
        }
        .artistSelectionPanel()
        .disabled(loading)
        .overlay {
            if loading { ProgressView("artwork_processing").padding().background(.regularMaterial, in: .rect(cornerRadius: 14)) }
        }
        .alert("artwork_upload_failed", isPresented: $failed) { Button("ok") {} }
        .onDisappear { job?.cancel() }
    }

    private func load(_ fetch: @escaping @MainActor () async -> Data?) {
        guard !loading else { return }
        loading = true
        job = Task {
            let input = await fetch()
            guard !Task.isCancelled else { return }
            let processed = await Task.detached(priority: .userInitiated) {
                input.flatMap { LibraryArtworkImageProcessor.processUpload($0) }
            }.value
            guard !Task.isCancelled else { return }
            loading = false
            if let processed {
                choose(.image(processed))
            } else {
                #if !os(tvOS)
                photo = nil
                #endif
                failed = true
            }
        }
    }

    private func coverData(for song: Song) async -> Data? {
        #if os(tvOS)
        if let id = song.albumID {
            let presentation = library.artworkPresentation(for: LibraryArtworkOwner(kind: .album, id: id))
            if let uploaded = presentation.uploadedContentID {
                return await Task.detached { MetadataAssetStore.shared.customArtworkData(contentID: uploaded) }.value
            }
            if let selected = presentation.selectedSong {
                return await store.songArtworkData(songID: selected.id, coverRef: selected.coverArtFileName, sourceID: selected.sourceID)
            }
        }
        return await store.songArtworkData(songID: song.id, coverRef: song.coverArtFileName, sourceID: song.sourceID)
        #else
        let image = await CachedArtworkView.resolveImage(
            coverRef: song.coverArtFileName, songID: song.id, size: 1024, sourceID: song.sourceID,
            filePath: song.filePath, fileFormat: song.fileFormat, sourceManager: sourceManager
        )
        return image?.platformPNGData()
        #endif
    }
}

private struct ArtistSelectionSavedImages: View {
    let library: MusicLibrary
    let select: (Source) -> Void
    @State private var images: [Source] = []

    enum Source: Hashable {
        case cover(String)
        #if os(tvOS)
        case transferred(String)
        #endif

        nonisolated func read() -> Data? {
            switch self {
            case .cover(let id): MetadataAssetStore.shared.customArtworkData(contentID: id)
            #if os(tvOS)
            case .transferred(let id): PlayerBackdropImageStore.data(id: id)
            #endif
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 16) {
                        ForEach(images, id: \.self) { source in
                            Thumbnail(source: source, select: select)
                        }
                    }
                    .padding(.horizontal)
                }
                .frame(height: ArtistSelectionLayout.thumbnail * 2.1)
            }
        }
        .task {
            var sources: [Source] = []
            #if os(tvOS)
            sources = PlayerBackdropSettingsStore.shared.customImageIDs.map(Source.transferred)
            #endif
            let overrides = library.artworkOverridesByOwner
            images = await Task.detached(priority: .userInitiated) { [sources] in
                let ids = Set(overrides.values.compactMap(\.uploadedContentID))
                return sources + ids.sorted().map(Source.cover)
            }.value
        }
    }

    private struct Thumbnail: View {
        let source: Source
        let select: (Source) -> Void
        @State private var thumbnail: CGImage?
        @State private var release = ReleaseAfterLayout()
        private let size = ArtistSelectionLayout.thumbnail * 1.5

        var body: some View {
            Group {
                if let thumbnail {
                    Button { select(source) } label: {
                        Image(decorative: thumbnail, scale: 1)
                            .resizable().scaledToFill().frame(width: size, height: size)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .artistSelectionRowStyle()
                    .accessibilityLabel(Text("artwork_choose_photo"))
                } else {
                    Color.clear.frame(width: size, height: size)
                }
            }
            .task(id: source) {
                let image = await Task.detached(priority: .utility) { [source] in
                    source.read().flatMap { PlayerBackdropImaging.decodedImage(data: $0, maxPixel: 240) }
                }.value
                if !Task.isCancelled { thumbnail = image }
            }
            .onAppear { release.cancelRelease() }
            .onDisappear { release.releaseAfterLayout { thumbnail = nil } }
        }
    }
}
