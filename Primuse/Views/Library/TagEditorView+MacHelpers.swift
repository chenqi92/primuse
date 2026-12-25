import PhotosUI
import PrimuseKit
import SwiftUI

struct TagEditorCandidates: Equatable, Sendable {
    var siblingNames: [String] = []
    var artistChips: [String] = []
    var genreChips: [String] = []
}

struct TagEditorQueueNavigationState: Equatable, Sendable {
    let index: Int
    let total: Int
    let previous: Song?
    let next: Song?

    var position: Int { index + 1 }
}

enum TagEditorMacQueueNavigation {
    static func state(queue: [Song], currentSongID: String) -> TagEditorQueueNavigationState? {
        guard queue.count > 1,
              let index = queue.firstIndex(where: { $0.id == currentSongID }) else {
            return nil
        }
        let previous = index > 0 ? queue[index - 1] : nil
        let next = index + 1 < queue.count ? queue[index + 1] : nil
        return TagEditorQueueNavigationState(
            index: index,
            total: queue.count,
            previous: previous,
            next: next
        )
    }
}

enum TagEditorCandidateLoader {
    /// macOS `TagEditorView` only renders `genreChipRow` (`cachedGenreChips`) and does not
    /// render filename-sibling or artist candidate chips, so macOS skips those queries.
    static var defaultIncludesFilenameAndArtistCandidates: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }

    static func topGenreChips(from genres: [LibraryGenre], limit: Int = 12) -> [String] {
        Array(
            genres
                .sorted {
                    $0.songCount == $1.songCount
                        ? $0.name.lowercased() < $1.name.lowercased()
                        : $0.songCount > $1.songCount
                }
                .prefix(max(0, limit))
                .map(\.name)
        )
    }

    @MainActor
    static func load(
        for song: Song,
        locationSong: Song,
        fileNameDisplay: String,
        sourceType: MusicSourceType?,
        library: MusicLibrary,
        includesFilenameAndArtistCandidates: Bool = defaultIncludesFilenameAndArtistCandidates
    ) async -> TagEditorCandidates {
        let reader: LibraryCatalogReader? = {
            if let readable = library.readableCatalogReader {
                return readable
            }
            if library.catalogHost?.mirror.caughtUpCatalog != nil {
                return library.catalogHost?.reader
            }
            return nil
        }()

        let genreChips: [String]
        if let reader {
            genreChips = (try? await reader.read { catalog in
                Self.topGenreChips(from: try catalog.genres())
            }) ?? []
        } else {
            genreChips = []
        }
        guard !Task.isCancelled else { return TagEditorCandidates() }

        guard includesFilenameAndArtistCandidates else {
            return TagEditorCandidates(
                siblingNames: [],
                artistChips: [],
                genreChips: genreChips
            )
        }

        let path = TagEditorView.filenamePath(for: locationSong, sourceType: sourceType)
        let directory = path.map { ($0 as NSString).deletingLastPathComponent } ?? ""
        let catalogDirectory = AlbumArtistInferencePolicy.directory(ofPath: locationSong.filePath)
        let sourceID = song.sourceID

        let siblings: [String]
        if directory.isEmpty {
            siblings = [fileNameDisplay]
        } else if let reader {
            let names = (try? await reader.read { catalog -> [String] in
                let directorySongs = try catalog.directorySongs(
                    sourceID: sourceID,
                    directory: catalogDirectory,
                    scope: .visible,
                    limit: 60
                )
                return Array(
                    (directorySongs ?? []).lazy
                        .compactMap { TagEditorView.filenamePath(for: $0, sourceType: sourceType) }
                        .filter { ($0 as NSString).deletingLastPathComponent == directory }
                        .prefix(60)
                        .map { ($0 as NSString).lastPathComponent }
                )
            }) ?? []
            guard !Task.isCancelled else { return TagEditorCandidates() }
            siblings = names.isEmpty ? [fileNameDisplay] : names
        } else {
            siblings = [fileNameDisplay]
        }

        let albumArtist: String?
        if let albumID = song.albumID, !albumID.isEmpty {
            let albumSongs = await library.albumSongsOffTheMain(albumID) ?? []
            guard !Task.isCancelled else { return TagEditorCandidates() }
            albumArtist = albumSongs.first { $0.artistName?.isEmpty == false }?.artistName
        } else {
            albumArtist = nil
        }

        let artistChips = await Task.detached(priority: .utility) {
            var artists: [String] = []
            var seenArtists = Set<String>()
            func appendArtist(_ value: String?) {
                guard let value, !value.isEmpty,
                      seenArtists.insert(value.lowercased()).inserted else { return }
                artists.append(value)
            }
            for candidate in FilenameTagParser.candidates(for: fileNameDisplay) {
                appendArtist(candidate.tags.artist)
            }
            for neighbour in FilenameTagParser.neighbouringArtists(from: siblings) {
                appendArtist(neighbour)
            }
            appendArtist(albumArtist)
            return Array(artists.prefix(5))
        }.value

        return TagEditorCandidates(
            siblingNames: siblings,
            artistChips: artistChips,
            genreChips: genreChips
        )
    }
}

#if os(macOS)
extension TagEditorView {
    var macCoverPickerControl: some View {
        Menu {
            Button {
                choosingPictureFile = true
            } label: {
                Label(String(localized: "artwork_choose_image_file"), systemImage: "folder")
            }
            .accessibilityIdentifier("tagEditor.cover.chooseFile")

            Button {
                choosingPhotoLibrary = true
            } label: {
                Label(String(localized: "artwork_choose_photo"), systemImage: "photo")
            }
            .accessibilityIdentifier("tagEditor.cover.choosePhoto")
        } label: {
            Label(String(localized: "tag_editor_mac_change_cover"), systemImage: "photo.on.rectangle")
                .font(PMFont.bodyM)
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(coverPickerUnavailable)
        .accessibilityIdentifier("tagEditor.cover.replace")
        .photosPicker(
            isPresented: $choosingPhotoLibrary,
            selection: $coverPickerItem,
            matching: .images,
            preferredItemEncoding: .current,
            photoLibrary: .shared()
        )
    }

    @ViewBuilder
    var macQueueNavigationBar: some View {
        if let nav = TagEditorMacQueueNavigation.state(queue: navigationQueue, currentSongID: song.id) {
            let controlsDisabled = isSaving || lyricsLoading || isLoadingCover
            HStack(spacing: 10) {
                Button {
                    if let previous = nav.previous { navigate(to: previous) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(nav.previous == nil ? PMColor.textFaint : PMColor.text)
                        .frame(width: 26, height: 26)
                        .background(PMColor.glassBtn, in: .rect(cornerRadius: 5))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
                .disabled(nav.previous == nil || controlsDisabled)
                .opacity(nav.previous == nil ? 0.45 : 1)
                .help(nav.previous?.title ?? "")
                .accessibilityIdentifier("tagEditor.queue.previous")

                VStack(spacing: 1) {
                    Text(nav.next.map {
                        String(format: String(localized: "tag_editor_next_song %@"), $0.title)
                    } ?? String(localized: "tag_editor_queue_last"))
                        .font(PMFont.bodyS)
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    Text(String(
                        format: String(localized: "tag_editor_queue_position %lld %lld"),
                        nav.position,
                        nav.total
                    ))
                    .font(PMFont.caption)
                    .foregroundStyle(PMColor.textMuted)
                }
                .frame(maxWidth: .infinity)

                Button {
                    if let next = nav.next { navigate(to: next) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(nav.next == nil ? PMColor.textFaint : PMColor.brand)
                        .frame(width: 26, height: 26)
                        .background(
                            nav.next == nil ? PMColor.glassBtn : PMColor.brand.opacity(0.14),
                            in: .rect(cornerRadius: 5)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    nav.next == nil ? PMColor.cardBorder : PMColor.brand.opacity(0.35),
                                    lineWidth: 0.5
                                )
                        }
                }
                .buttonStyle(.plain)
                .disabled(nav.next == nil || controlsDisabled)
                .opacity(nav.next == nil ? 0.45 : 1)
                .help(nav.next?.title ?? "")
                .accessibilityIdentifier("tagEditor.queue.next")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(PMColor.bgElev.opacity(0.56))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("tagEditor.queue.bar")
        }
    }
}
#endif
