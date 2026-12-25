import Foundation
import os
import PrimuseKit

enum SidecarMetadataLoader {
    /// Finds cover art file that matches the audio file name
    /// e.g., song.flac → song.jpg, song.png
    /// Also checks folder-level covers: cover.jpg, folder.jpg, album.jpg, then a
    /// picture named after the folder or, when known, the album / book title
    /// (`FolderCoverNamePolicy`).
    static func findCoverArt(for audioURL: URL, albumTitle: String? = nil) -> URL? {
        let directory = audioURL.deletingLastPathComponent()
        let baseName = audioURL.deletingPathExtension().lastPathComponent

        // 优先级：同名（song.jpg）→ song-cover.jpg（foobar2000/MusicBee）→ cover/folder/album…
        // → 以文件夹或专辑、书名命名的图（书名/书名.jpg）。逐个探测、不列目录；大小写变体见
        // `SidecarCoverProbeNames`。
        let names = SidecarCoverProbeNames.names(for: [baseName, "\(baseName)-cover"], varyingStemCase: false)
            + SidecarCoverProbeNames.names(for: PrimuseConstants.folderCoverNames, varyingStemCase: true)
            + SidecarCoverProbeNames.names(
                for: FolderCoverNamePolicy.probeStems(folderName: directory.lastPathComponent, albumTitle: albumTitle),
                varyingStemCase: false
            )
        if let cover = firstExisting(names, in: directory) { return cover }

        // Priority 5: a disc subfolder (CD1, Disc 2) borrows the album folder's cover.
        let album = directory.deletingLastPathComponent()
        guard DiscFolderPolicy.isDiscFolderName(directory.lastPathComponent),
              album.path != directory.path,
              !FolderCoverNamePolicy.isGenericDirectory(named: album.lastPathComponent) else { return nil }
        let albumNames = SidecarCoverProbeNames.names(for: PrimuseConstants.folderCoverNames, varyingStemCase: true)
            + SidecarCoverProbeNames.names(
                for: FolderCoverNamePolicy.probeStems(folderName: album.lastPathComponent, albumTitle: albumTitle),
                varyingStemCase: false
            )
        return firstExisting(albumNames, in: album)
    }

    private static func firstExisting(_ names: [String], in directory: URL) -> URL? {
        for name in names {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Finds lyrics file that matches the audio file name
    /// e.g., song.flac → song.lrc
    ///
    /// A bounded number of `fileExists` probes, so a bulk loop may call it
    /// once per song. The language-tagged names live in
    /// `findLanguageTaggedLyrics(for:index:)` because those need the whole
    /// directory.
    static func findLyrics(for audioURL: URL) -> URL? {
        let directory = audioURL.deletingLastPathComponent()
        let baseName = audioURL.deletingPathExtension().lastPathComponent

        for ext in PrimuseConstants.readableLyricsExtensions {
            for candidateExt in [ext, ext.uppercased()] {
                let lyricsURL = directory.appendingPathComponent("\(baseName).\(candidateExt)")
                if FileManager.default.fileExists(atPath: lyricsURL.path) {
                    return lyricsURL
                }
            }
        }

        if let cached = directoryLyricsIndex(in: directory) {
            if let canonicalMatch = canonicalCaseInsensitiveMatch(
                baseName: baseName,
                orderedExtensions: PrimuseConstants.readableLyricsExtensions,
                in: cached.fileNames
            ) {
                return directory.appendingPathComponent(canonicalMatch)
            }
            // 有声书/播客目录下额外支持带语言后缀或按集数/章节序号对应的同目录字幕文件。
            if SpokenTranscriptImportMatcher.directoryNamesSpokenWord(
                path: audioURL.path,
                fileNames: [audioURL.lastPathComponent]
            ) {
                if let tagged = cached.index.bestMatch(baseName: baseName) {
                    let candidate = directory.appendingPathComponent(tagged)
                    if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
                }
                if let matched = cached.spokenWordMatches[audioURL.lastPathComponent] {
                    let candidate = directory.appendingPathComponent(matched)
                    if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
                }
            }
        }

        return nil
    }

    /// Finds `<base>.<lang>.vtt` / `.srt` — what yt-dlp writes and what media
    /// server users name their external subtitles. Only ever called after
    /// `findLyrics(for:)` came back empty.
    /// - Parameter index: the caller's per-directory index. It is required on
    ///   purpose: answering this needs the whole directory, and a caller that
    ///   could omit it would list the folder once per song. The playback-time
    ///   lookups stay on `findLyrics(for:)` for the same reason — they look
    ///   into the audio cache, one flat directory per source whose generated
    ///   names can never carry a language suffix.
    static func findLanguageTaggedLyrics(
        for audioURL: URL,
        index: LanguageTaggedLyricsIndex
    ) -> URL? {
        let directory = audioURL.deletingLastPathComponent()
        let baseName = audioURL.deletingPathExtension().lastPathComponent
        guard let name = index.bestMatch(baseName: baseName) else { return nil }
        return directory.appendingPathComponent(name)
    }

    /// Finds a same-name music video sidecar.
    /// e.g., song.flac -> song.mp4 / song.m4v / song.mov
    static func findMusicVideo(for audioURL: URL) -> URL? {
        let directory = audioURL.deletingLastPathComponent()
        let baseName = audioURL.deletingPathExtension().lastPathComponent

        for ext in PrimuseConstants.supportedMusicVideoExtensions {
            for candidateExt in [ext, ext.uppercased()] {
                let videoURL = directory.appendingPathComponent("\(baseName).\(candidateExt)")
                if videoURL != audioURL, !EmbeddedMediaTrackInventory.isStemFileName(videoURL.lastPathComponent),
                   FileManager.default.fileExists(atPath: videoURL.path) {
                    return videoURL
                }
            }
        }

        if let cached = directoryLyricsIndex(in: directory),
           let match = canonicalCaseInsensitiveMatch(
               baseName: baseName,
               orderedExtensions: PrimuseConstants.supportedMusicVideoExtensions,
               in: cached.fileNames,
               excludingFileName: audioURL.lastPathComponent,
               rejectStems: true
           ) {
            return directory.appendingPathComponent(match)
        }

        return nil
    }

    private static func canonicalCaseInsensitiveMatch(
        baseName: String,
        orderedExtensions: [String],
        in fileNames: [String],
        excludingFileName: String? = nil,
        rejectStems: Bool = false
    ) -> String? {
        let normalizedStem = baseName.precomposedStringWithCanonicalMapping
        var byExt: [String: String] = [:]
        for fileName in fileNames {
            if let excludingFileName,
               fileName.precomposedStringWithCanonicalMapping == excludingFileName.precomposedStringWithCanonicalMapping {
                continue
            }
            if rejectStems, EmbeddedMediaTrackInventory.isStemFileName(fileName) { continue }
            let ext = (fileName as NSString).pathExtension.lowercased()
            guard !ext.isEmpty, byExt[ext] == nil else { continue }
            let stem = (fileName as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping
            if stem.caseInsensitiveCompare(normalizedStem) == .orderedSame {
                byExt[ext] = fileName
            }
        }
        for ext in orderedExtensions {
            if let found = byExt[ext] { return found }
        }
        return nil
    }

    /// Loads cover art data for a given audio file
    static func loadCoverArt(for audioURL: URL) -> Data? {
        guard let coverURL = findCoverArt(for: audioURL) else { return nil }
        return try? Data(contentsOf: coverURL)
    }

    /// Loads and parses lyrics for a given audio file
    static func loadLyrics(for audioURL: URL) -> [LyricLine]? {
        guard let lyricsURL = findLyrics(for: audioURL) else { return nil }
        return loadLyrics(at: lyricsURL)
    }

    private struct DirectoryLyricsIndex {
        let directory: URL
        let modified: Date?
        let fileNames: [String]
        let index: LanguageTaggedLyricsIndex
        let spokenWordMatches: [String: String]
    }

    private static let lastDirectory = OSAllocatedUnfairLock<DirectoryLyricsIndex?>(initialState: nil)

    /// A scan reads many songs from one directory. Reuse its names until the directory changes.
    private static func directoryLyricsIndex(in directory: URL) -> DirectoryLyricsIndex? {
        let modified = try? directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if let modified, let cached = lastDirectory.withLock({ $0 }),
           cached.directory == directory, cached.modified == modified { return cached }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        let entry = DirectoryLyricsIndex(
            directory: directory,
            modified: modified,
            fileNames: names,
            index: LanguageTaggedLyricsIndex(fileNames: names),
            spokenWordMatches: SpokenTranscriptImportMatcher.directorySidecarMatches(fileNames: names)
        )
        if modified != nil {
            lastDirectory.withLock { $0 = entry }
        }
        return entry
    }

    private static func lyricsIndex(in directory: URL) -> LanguageTaggedLyricsIndex? {
        directoryLyricsIndex(in: directory)?.index
    }

    static func loadLyrics(at url: URL) -> [LyricLine]? {
        guard let primary = try? LyricsParser.parse(from: url) else { return nil }
        let name = url.lastPathComponent
        let directory = url.deletingLastPathComponent()
        guard LyricsSidecarSelectionPolicy.chineseLRCName(forPrimary: name) != nil,
              let index = lyricsIndex(in: directory),
              let companion = index.translationTrack(forPrimary: name, baseName: url.deletingPathExtension().lastPathComponent)
        else { return primary }
        let translationURL = directory.appendingPathComponent(companion)
        guard let values = try? translationURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let size = values.fileSize,
              size > 0, size <= LyricsSidecarTargetPolicy.maximumContentByteCount,
              let translation = try? LyricsParser.parse(from: translationURL) else { return primary }
        return LyricsTranslationTrackPolicy.merging(primary: primary, translation: translation, companionFileName: companion) ?? primary
    }
}
