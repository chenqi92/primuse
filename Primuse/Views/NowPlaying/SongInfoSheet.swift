import SwiftUI
import PrimuseKit

struct SongInfoSheet: View {
    let song: Song
    private var catalogSong: Song {
        Self.shownSong(opened: song, stored: library.song(id: song.id), edit: savedEdit)
    }
    private var contentMetadata: SongContentMetadata? { catalogSong.contentMetadata }
    @Environment(\.dismiss) private var dismiss
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(MetadataBackfillService.self) private var metadataBackfill
    @Environment(SourcesStore.self) private var sourcesStore
    @State private var showSimilarSongs = false
    @State private var showTagEditor = false
    /// 在这里改完存下的那一份,信息页立刻按它显示。
    @State private var savedEdit: SavedEdit?
    @State private var resolvedServerFilePath: String?
    private let history = PlayHistoryStore.shared

    @State private var playbackStats = PlayHistoryStore.SongPlaybackStats(playCount: 0, lastPlayedAt: nil)

    /// 在这一页存下的改动,和存下那一刻曲库里的那一行。
    struct SavedEdit: Equatable {
        let song: Song
        let storedRow: Song?
    }

    struct CreditRow: Identifiable, Equatable {
        let id: String
        let label: String
        let value: String
    }

    static func creditRows(for song: Song) -> [CreditRow] {
        var rows: [CreditRow] = []
        if let lyricist = song.displayLyricist {
            rows.append(CreditRow(
                id: "lyricist",
                label: String(localized: "song_info_lyricist"),
                value: lyricist
            ))
        }
        if let composer = song.displayComposer {
            rows.append(CreditRow(
                id: "composer",
                label: String(localized: "tag_editor_composer"),
                value: composer
            ))
        }
        return rows
    }

    /// 这一页照哪一份显示。刚存下的先顶上;曲库里的那一行后来又变了(后台刮到的、别处改的),就照曲库的来。
    static func shownSong(opened: Song, stored: Song?, edit: SavedEdit?) -> Song {
        if let edit, edit.song.id == opened.id, edit.storedRow == stored { return edit.song }
        return stored ?? opened
    }

    private func rememberEdit(_ edited: Song) {
        savedEdit = SavedEdit(song: edited, storedRow: library.song(id: song.id))
    }

    private var sourceName: String? {
        sourcesStore.source(id: catalogSong.sourceID)?.name
    }

    private var displayPath: String? {
        var current = catalogSong
        if let resolved = SongPathPresentationPolicy.resolvedServerFilePath(
            existing: current.serverFilePath,
            fetched: resolvedServerFilePath
        ) {
            current.serverFilePath = resolved
        }
        return SongPathPresentationPolicy.displayPath(for: current, sourceType: sourcesStore.source(id: current.sourceID)?.type)
    }

    /// 「编辑」改的那一行,同播放页的「编辑标签」:Apple Music 正在放的目录歌改资料库里那一份,
    /// 资料库里没有的、播客单集没处存,不给改。
    private var tagEditorSong: Song? {
        let current = catalogSong
        guard !PodcastPlaybackSong.isEpisode(current) else { return nil }
        guard current.sourceID == AppleMusicLibraryService.systemSourceID else { return current }
        return library.song(id: NowPlayingLibraryActions.locationSongID(for: current, library: library))
    }

    @MainActor
    static func showsSimilarSongs(for song: Song, store: SpokenWordStore = .shared) -> Bool {
        !PodcastPlaybackSong.isEpisode(song) && store.isMusic(song)
    }

    @MainActor
    static func syncUpdatedSongAfterTagSave(_ updated: Song, original: Song, player: AudioPlayerService?) {
        CachedArtworkView.invalidateCache(for: updated.id)
        if let oldRef = original.coverArtFileName {
            CachedArtworkView.invalidateCache(for: oldRef)
        }
        guard let player else { return }
        player.syncSongMetadata(updated)
        if player.currentSong?.id == updated.id || player.currentSong?.id == original.id {
            player.forceRefreshNowPlayingArtwork()
        }
    }

    private func handleTagEditorSaved(_ updated: Song, original: Song) {
        rememberEdit(updated)
        Self.syncUpdatedSongAfterTagSave(updated, original: original, player: player)
    }

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            legacyBody
            #endif
        }
        .task(id: SongPlayCountRequest(song.id)) {
            guard let stats = try? await history.lifetimeStats(for: [song.id]), !Task.isCancelled else { return }
            playbackStats = stats[song.id] ?? .init(playCount: 0, lastPlayedAt: nil)
        }
        .task(id: song.id) {
            _ = await metadataBackfill.rereadTagsForPlayback(songID: song.id, expectedSourceID: song.sourceID)
        }
        .task(id: song.id) {
            await sourceManager.refreshArtworkForFocusedSong(library.song(id: song.id) ?? song)
        }
        .task(id: song.id) {
            resolvedServerFilePath = nil
            let current = library.song(id: song.id) ?? song
            let source = sourcesStore.source(id: current.sourceID)
            guard SongPathPresentationPolicy.needsServerFilePathRefresh(for: current, sourceType: source?.type) else { return }
            let fetched = await sourceManager.refreshServerFilePath(for: current, in: library, source: source)
            guard !Task.isCancelled else { return }
            resolvedServerFilePath = fetched
        }
    }

    #if !os(macOS)
    private var legacyBody: some View {
        let current = catalogSong
        return NavigationStack {
            List {
                // 歌名、艺术家、专辑能长按拷贝(#84), 跟版权那一行一样。
                infoRow(String(localized: "title_label"), current.title)
                    .textSelection(.enabled)
                if contentMetadata?.isExplicit == true {
                    infoRow(String(localized: "content_rating"), String(localized: "content_explicit"))
                }
                if let copyright = contentMetadata?.copyright {
                    infoRow(String(localized: "copyright_label"), copyright, multiline: true)
                        .textSelection(.enabled)
                }
                if let artist = library.artistDisplayName(for: current) {
                    infoRow(String(localized: "artist_label"), artist)
                        .textSelection(.enabled)
                }
                if let album = current.albumDisplayTitle {
                    infoRow(String(localized: "album_label"), album)
                        .textSelection(.enabled)
                }
                if let name = current.displayAlbumArtistName(configuration: library.artistNameConfiguration) {
                    infoRow(String(localized: "album_metadata_album_artist"), name, multiline: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("songInfo.row.albumArtist")
                }
                ForEach(Self.creditRows(for: current)) { row in
                    infoRow(row.label, row.value, multiline: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("songInfo.row.\(row.id)")
                }
                if let genre = current.genre { infoRow(String(localized: "genre_label"), genre) }
                if let date = current.releaseDateText { infoRow(String(localized: "library_release_date_title"), date) }
                if let disc = current.discNumber { infoRow(String(localized: "disc_label"), "\(disc)") }
                if let track = current.trackNumber { infoRow(String(localized: "track_label"), "\(track)") }

                Section(String(localized: "playback_info")) {
                    infoRow(String(localized: "stats_play_count"), playbackStats.playCount.formatted())
                    infoRow(
                        String(localized: "last_played_label"),
                        playbackStats.lastPlayedAt?.formatted(date: .abbreviated, time: .shortened)
                            ?? String(localized: "no_recorded_playback")
                    )
                    Text(playbackHistoryNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    SongSpeedPitchInfoRows(song: current)
                }

                Section(String(localized: "library_info")) {
                    if let serverPlayCount = current.serverPlayCount {
                        infoRow(
                            String(localized: "server_play_count_label"),
                            serverPlayCount.formatted()
                        )
                    }
                    infoRow(String(localized: "date_added_label"), current.dateAdded.formatted(date: .long, time: .omitted))
                    if let lastModified = current.lastModified {
                        infoRow(String(localized: "last_modified_label"), lastModified.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let sourceName {
                        infoRow(String(localized: "source_label"), sourceName)
                    }
                    if let displayPath {
                        infoRow(
                            String(localized: "file_location_label"),
                            displayPath,
                            monospaced: true,
                            multiline: true
                        )
                        .textSelection(.enabled)
                    }
                }

                Section(String(localized: "technical_info")) {
                    TrackInspectionButton(song: current)
                    infoRow(String(localized: "format_label"), current.detailedFormatName)
                    if let sampleRate = current.formattedSampleRate {
                        infoRow(String(localized: "sample_rate_label"), sampleRate)
                    }
                    if let bitDepth = current.formattedBitDepthDetail {
                        infoRow(String(localized: "bit_depth_label"), bitDepth)
                    }
                    if let bitRate = current.formattedBitRate {
                        infoRow(String(localized: "songs_column_bitrate"), bitRate)
                    }
                    if let fileSize = formattedFileSize {
                        infoRow(String(localized: "file_size_label"), fileSize)
                    }
                    infoRow(String(localized: "duration_label"), formatDuration(current.duration))
                }

            }
            .navigationTitle(String(localized: "song_info"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if Self.showsSimilarSongs(for: current) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showSimilarSongs = true
                        } label: {
                            Label(String(localized: "similar_songs"), systemImage: "sparkles")
                        }
                        .accessibilityHint(Text("similar_songs_accessibility_hint"))
                    }
                }
                if tagEditorSong != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(String(localized: "edit")) { showTagEditor = true }
                            .accessibilityIdentifier("songInfo.edit")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "done")) { dismiss() }
                }
            }
            .sheet(isPresented: $showTagEditor) {
                if let target = tagEditorSong {
                    TagEditorView(song: target) { handleTagEditorSaved($0, original: target) }
                        .presentationDetents([.large])
                        .playerPresentationColorScheme()
                }
            }
            .sheet(isPresented: $showSimilarSongs) {
                // 从播放页打开的歌曲信息里再弹出的,同样跟「播放页始终用深色」。
                SimilarSongsSheet(seed: song)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .playerPresentationColorScheme()
            }
        }
    }
    #endif

    #if os(macOS)
    private struct MacSongInfoRow: Identifiable {
        let id: String
        let label: String
        let value: String
        let monospace: Bool
    }

    private var macBody: some View {
        let current = catalogSong
        return VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 18) {
                CachedArtworkView(
                    coverRef: current.coverArtFileName,
                    songID: current.id,
                    size: 120,
                    cornerRadius: 8,
                    sourceID: current.sourceID,
                    filePath: current.filePath,
                    fileFormat: current.fileFormat
                )
                .shadow(color: .black.opacity(0.20), radius: 12, y: 6)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text("song_info")
                        .font(.system(size: 11, weight: .semibold))
                        .textCase(.uppercase)
                        .foregroundStyle(PMColor.textFaint)
                        .accessibilityAddTraits(.isHeader)
                    Text(current.title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(PMColor.text)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text(library.artistDisplayName(for: current) ?? String(localized: "unknown_artist"))
                        .font(.system(size: 13))
                        .foregroundStyle(PMColor.textMuted)
                        .lineLimit(1)
                        .textSelection(.enabled)
                    Text(current.albumDisplayTitle ?? "—")
                        .font(.system(size: 12.5))
                        .foregroundStyle(PMColor.textMuted)
                        .lineLimit(1)
                        .textSelection(.enabled)
                    let showsSimilar = Self.showsSimilarSongs(for: current)
                    if showsSimilar || tagEditorSong != nil {
                        HStack(spacing: 8) {
                            if showsSimilar {
                                macHeaderButton("similar_songs", systemImage: "sparkles") { showSimilarSongs = true }
                                    .accessibilityHint(Text("similar_songs_accessibility_hint"))
                            }
                            if tagEditorSong != nil {
                                macHeaderButton("edit", systemImage: "pencil") { showTagEditor = true }
                                    .accessibilityIdentifier("songInfo.edit")
                            }
                        }
                        .padding(.top, 5)
                    }
                }
                .accessibilityElement(children: .contain)

                Spacer()

                PMRoundBtn(icon: "xmark", size: 26, iconSize: 11, style: .glass,
                           help: "done") {
                    dismiss()
                }
            }
            .padding(22)
            .background(PMColor.card.opacity(0.54))
            .accessibilityElement(children: .contain)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(macInfoRows) { row in
                            HStack(alignment: .firstTextBaseline, spacing: 18) {
                                Text(verbatim: row.label)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(PMColor.textMuted)
                                    .frame(width: 120, alignment: .leading)
                                Text(verbatim: row.value)
                                    .font(row.monospace
                                          ? .system(size: 12.5, design: .monospaced)
                                          : .system(size: 12.5))
                                    .foregroundStyle(PMColor.text)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityIdentifier("songInfo.row.\(row.id)")
                            .accessibilityLabel(Text(verbatim: row.label))
                            .accessibilityValue(Text(verbatim: row.value))
                            .accessibilityAction(named: Text("copy_action")) {
                                SongTextPasteboard.copy(row.value)
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("songInfo.metadataList")

                    SongSpeedPitchInfoRows(song: current)

                    Text(playbackHistoryNote)
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("songInfo.playbackHistoryNote")
                }
                .padding(22)
            }

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            HStack {
                TrackInspectionButton(song: current)
                    .buttonStyle(.borderless)
                Spacer()

                Button(String(localized: "done")) { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .background(PMColor.brand, in: .rect(cornerRadius: 6))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
        .frame(width: 500, height: 620)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PMColor.bg.opacity(0.84))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        .similarSongsPanel(isPresented: $showSimilarSongs, seed: current)
        .sheet(isPresented: $showTagEditor) {
            if let target = tagEditorSong {
                TagEditorView(song: target) { handleTagEditorSaved($0, original: target) }
            }
        }
    }

    private func macHeaderButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(Text(title))
    }

    private var macInfoRows: [MacSongInfoRow] {
        let current = catalogSong
        var rows: [MacSongInfoRow] = [
            .init(id: "title", label: String(localized: "title_label"), value: current.title, monospace: false),
        ]
        if contentMetadata?.isExplicit == true {
            rows.append(.init(id: "contentRating", label: String(localized: "content_rating"), value: String(localized: "content_explicit"), monospace: false))
        }
        if let copyright = contentMetadata?.copyright {
            rows.append(.init(id: "copyright", label: String(localized: "copyright_label"), value: copyright, monospace: false))
        }
        if let artist = library.artistDisplayName(for: current) {
            rows.append(.init(id: "artist", label: String(localized: "artist_label"), value: artist, monospace: false))
        }
        if let album = current.albumDisplayTitle { rows.append(.init(id: "album", label: String(localized: "album_label"), value: album, monospace: false)) }
        if let name = current.displayAlbumArtistName(configuration: library.artistNameConfiguration) {
            rows.append(.init(id: "albumArtist", label: String(localized: "album_metadata_album_artist"), value: name, monospace: false))
        }
        for row in Self.creditRows(for: current) {
            rows.append(.init(id: row.id, label: row.label, value: row.value, monospace: false))
        }
        if let genre = current.genre { rows.append(.init(id: "genre", label: String(localized: "genre_label"), value: genre, monospace: false)) }
        if let date = current.releaseDateText { rows.append(.init(id: "year", label: String(localized: "library_release_date_title"), value: date, monospace: false)) }
        if let disc = current.discNumber { rows.append(.init(id: "disc", label: String(localized: "disc_label"), value: "\(disc)", monospace: false)) }
        if let track = current.trackNumber { rows.append(.init(id: "track", label: String(localized: "track_label"), value: "\(track)", monospace: false)) }
        rows.append(.init(id: "playCount", label: String(localized: "stats_play_count"), value: playbackStats.playCount.formatted(), monospace: false))
        rows.append(.init(id: "lastPlayed", label: String(localized: "last_played_label"), value: playbackStats.lastPlayedAt?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "no_recorded_playback"), monospace: false))
        if let serverPlayCount = current.serverPlayCount {
            rows.append(.init(id: "serverPlayCount", label: String(localized: "server_play_count_label"), value: serverPlayCount.formatted(), monospace: false))
        }
        rows.append(.init(id: "dateAdded", label: String(localized: "date_added_label"), value: current.dateAdded.formatted(date: .long, time: .omitted), monospace: false))
        if let lastModified = current.lastModified {
            rows.append(.init(id: "lastModified", label: String(localized: "last_modified_label"), value: lastModified.formatted(date: .abbreviated, time: .shortened), monospace: false))
        }
        rows.append(.init(id: "format", label: String(localized: "format_label"), value: current.detailedFormatName, monospace: false))
        if let sampleRate = current.formattedSampleRate {
            rows.append(.init(id: "sampleRate", label: String(localized: "sample_rate_label"), value: sampleRate, monospace: false))
        }
        if let bitDepth = current.formattedBitDepthDetail {
            rows.append(.init(id: "bitDepth", label: String(localized: "bit_depth_label"), value: bitDepth, monospace: false))
        }
        if let bitRate = current.formattedBitRate {
            rows.append(.init(id: "bitRate", label: String(localized: "songs_column_bitrate"), value: bitRate, monospace: false))
        }
        if let fileSize = formattedFileSize {
            rows.append(.init(id: "fileSize", label: String(localized: "file_size_label"), value: fileSize, monospace: false))
        }
        rows.append(.init(id: "duration", label: String(localized: "duration_label"), value: formatDuration(current.duration), monospace: false))
        if let sourceName {
            rows.append(.init(id: "source", label: String(localized: "source_label"), value: sourceName, monospace: false))
        }
        if let displayPath {
            rows.append(.init(id: "fileLocation", label: String(localized: "file_location_label"), value: displayPath, monospace: true))
        }
        return rows
    }
    #endif

    private var playbackHistoryNote: String {
        let settings = ScrobbleSettingsStore.shared
        if settings.countsListeningHistoryByRule, SpokenWordStore.shared.isMusic(catalogSong) {
            let rule = settings.listenCountRule
            let percent = rule.effectivePercent.formatted(.percent)
            let threshold = rule.countsAfterFourMinutes
                ? String(format: String(localized: "listen_rule_summary_long_track_format"), percent)
                : percent
            return String(format: String(localized: "playback_history_note_rule_format"), threshold)
        }
        return String(format: String(localized: "playback_history_note"),
            Int(PlayHistoryStore.recordedThresholdSec))
    }

    private var formattedFileSize: String? {
        guard catalogSong.fileSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: catalogSong.fileSize, countStyle: .file)
    }

    private func infoRow(
        _ label: String,
        _ value: String,
        monospaced: Bool = false,
        multiline: Bool = false
    ) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(monospaced ? .callout.monospaced() : .body)
                .fontWeight(.medium)
                .lineLimit(multiline ? nil : (monospaced ? 3 : 1))
                .fixedSize(horizontal: false, vertical: multiline)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(value))
    }

    private func formatDuration(_ t: TimeInterval) -> String {
        t.formattedDuration
    }
}
