import CryptoKit
import Foundation
import ImageIO
import PrimuseKit

/// One of a song's lyric files as the directory listing shows it.
struct LyricsSidecarTranslation: Sendable, Equatable {
    let path: String
    let fileName: String
    let size: Int64
}

struct LyricsSidecarDocument: Sendable, Equatable {
    let name: String
    /// Address `fetchRange` reads it at.
    let path: String
    let size: Int64
    let modifiedDate: Date?
    var translation: LyricsSidecarTranslation? = nil
}

struct LyricsSidecarTarget: Sendable, Equatable {
    /// Stable address accepted by the provider's upload operation. ID-backed
    /// sources commonly encode the source item plus a suffix here.
    var targetPath: String
    let fileName: String
    /// Directory/container accepted by `listFiles(at:)`. Opaque-ID providers
    /// must supply the source item's actual parent ID instead of deriving this
    /// from the synthetic upload address.
    let containerPath: String
    let exists: Bool
    /// Address of the currently existing sidecar, when one exists. This can be
    /// different from `targetPath` on providers whose reads/deletes require the
    /// uploaded item's own opaque ID.
    let existingPath: String?
    let existingSize: Int64?
    /// Address of the `<base>.ttml`/`.lrc` beside a read-only document. Only a provider
    /// whose `targetPath` is an encoded address supplies it; a plain path or
    /// an ID-plus-suffix address is rewritten textually instead.
    var writableSiblingPath: String?
    /// The song's own base name. A language-tagged document such as
    /// `song.en.vtt` is saved as `song.ttml`, and the base cannot be guessed
    /// from the document's name: a song genuinely called `A.en` would lose its
    /// sidecar to `A.ttml`.
    let songBaseName: String?
    /// Address of the track that translates an `-orig` subtitle document. It
    /// rides along with the read view because this is the only place that has
    /// the directory listing the companion has to be found in.
    let translationPath: String?
    /// Its listed name: on an ID-addressed provider `translationPath` is an
    /// opaque identifier, and the language tag only exists in the name.
    let translationFileName: String?
    let translationSize: Int64?
    /// Where a save goes when the document read here is shared by several
    /// songs: a CUE virtual track that only has the image's album-wide
    /// `<image>.lrc` gets its own per-track file instead of rewriting the
    /// lyrics of every other track.
    var separateWritePath: String?
    let separateWriteFileName: String?
    /// Every lyric file of the song in the listing this target was resolved
    /// from, in the order the lyric sources page numbers them. Empty where a
    /// resolver cannot tell (a CUE virtual track reads one assigned file).
    let documents: [LyricsSidecarDocument]

    /// Source image name checked again by ID-addressed providers before uploading a track's file.
    var cueImageBaseName: String?
    var unresolvedCueTrack = false

    var canModifyCurrentDocument: Bool { !unresolvedCueTrack && separateWritePath == nil }

    var expectedAudioBaseName: String {
        cueImageBaseName ?? (fileName as NSString).deletingPathExtension
    }

    init(
        targetPath: String,
        fileName: String,
        containerPath: String? = nil,
        exists: Bool,
        existingPath: String? = nil,
        existingSize: Int64? = nil,
        writableSiblingPath: String? = nil,
        songBaseName: String? = nil,
        translationPath: String? = nil,
        translationFileName: String? = nil,
        translationSize: Int64? = nil,
        separateWritePath: String? = nil,
        separateWriteFileName: String? = nil,
        documents: [LyricsSidecarDocument] = [],
        cueImageBaseName: String? = nil
    ) {
        self.targetPath = targetPath
        self.fileName = fileName
        self.containerPath = containerPath
            ?? ((targetPath as NSString).deletingLastPathComponent.isEmpty
                ? "/"
                : (targetPath as NSString).deletingLastPathComponent)
        self.exists = exists
        self.existingPath = exists ? existingPath : nil
        self.existingSize = exists ? existingSize : nil
        self.writableSiblingPath = writableSiblingPath
        self.songBaseName = songBaseName
        self.translationPath = translationPath
        self.translationFileName = translationFileName
        self.translationSize = translationSize
        self.separateWritePath = separateWritePath
        self.separateWriteFileName = separateWriteFileName
        self.documents = documents
        self.cueImageBaseName = cueImageBaseName
    }
}

struct LyricsSidecarWriteReceipt: Sendable, Equatable {
    let requestedTargetPath: String
    let writtenPath: String
    let fileName: String
    let containerPath: String
    let remoteSize: Int64
    let readback: Data
}

enum LyricsSidecarTargetPolicy {
    /// Optional task-local observer bound by read-only lyrics resolution to
    /// capture `(sourceID, containerPath, items)` without affecting write paths.
    @TaskLocal
    static var listingObserver: (@Sendable (_ sourceID: String, _ containerPath: String, _ items: [RemoteFileItem]) -> Void)?

    /// 写回、编辑器打开原文的上限。
    static let maximumContentByteCount = 4 * 1_024 * 1_024
    /// 有声书、播客的文字稿只读来显示时的上限:一本几十小时的书,TTML 文字稿
    /// 十几 MB 很常见(#420)。编辑和写回仍按上面的 4 MB。
    static let maximumSpokenWordReadByteCount = 32 * 1_024 * 1_024

    @MainActor
    static func maximumReadByteCount(for song: Song) -> Int {
        SpokenWordStore.shared.isSpokenWord(song)
            ? maximumSpokenWordReadByteCount
            : maximumContentByteCount
    }

    static func resolve(
        for song: Song,
        using connector: any MusicSourceConnector,
        request: LyricsDocumentRequest
    ) async throws -> LyricsSidecarTarget {
        let preferredTargetPath = preferredTargetPath(for: song)
        let directory = (preferredTargetPath as NSString).deletingLastPathComponent
        let containerPath = directory.isEmpty ? "/" : directory
        let songBase = (((song.filePath as NSString).lastPathComponent) as NSString)
            .deletingPathExtension
        let items = try await connector.listFiles(at: containerPath)
        return try await resolveListing(
            for: song, songBase: songBase, containerPath: containerPath, items: items,
            using: connector, request: request, defaultPath: preferredTargetPath
        )
    }

    /// The song's current lyric document — or the one `request` names. This
    /// is the read view: a read-only format such as `.vtt` is returned here so
    /// the editor and the loader see what the user actually has, and
    /// `writeTarget(for:)` keeps it out of the write path.
    static func uniqueExistingItem(
        baseName: String,
        in items: [RemoteFileItem],
        request: LyricsDocumentRequest
    ) throws -> RemoteFileItem? {
        let candidates = uniqueFiles(in: items)
        switch LyricsSidecarSelectionPolicy.select(
            request,
            baseName: baseName,
            names: candidates.map(\.name)
        ) {
        case .none:
            return nil
        case .item(let index):
            return candidates[index]
        case .conflict:
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
    }

    /// Every lyric file of the song in the listing, numbered the way the
    /// lyric sources page shows them.
    static func documents(baseName: String, in items: [RemoteFileItem]) -> [LyricsSidecarDocument] {
        let candidates = uniqueFiles(in: items)
        let names = candidates.map(\.name)
        let documents = LyricsSidecarSelectionPolicy.documents(baseName: baseName, names: names)
        guard !documents.isEmpty else { return [] }
        let index = LanguageTaggedLyricsIndex(fileNames: names)
        return documents.map { position in
            let item = candidates[position]
            let companion = index.translationTrack(forPrimary: item.name, baseName: baseName)
                .flatMap { name in candidates.first { $0.name == name } }
            return LyricsSidecarDocument(
                name: item.name, path: item.path, size: item.size, modifiedDate: item.modifiedDate,
                translation: companion.map { LyricsSidecarTranslation(path: $0.path, fileName: $0.name, size: $0.size) }
            )
        }
    }

    /// A provider may list the same object twice; sorting keeps the choice
    /// reproducible when two candidates are otherwise equal.
    private static func uniqueFiles(in items: [RemoteFileItem]) -> [RemoteFileItem] {
        var uniqueByPath: [String: RemoteFileItem] = [:]
        for item in items where !item.isDirectory {
            uniqueByPath[item.path] = item
        }
        return uniqueByPath.values.sorted { $0.path < $1.path }
    }

    /// The track that translates the document `uniqueExistingItem` just
    /// picked, when the listing holds one. It changes nothing about which
    /// document the song reads; it only travels with it so the loader can
    /// attach it line by line.
    static func translationTrackItem(
        forPrimary existing: RemoteFileItem?,
        baseName: String,
        in items: [RemoteFileItem]
    ) -> RemoteFileItem? {
        guard let existing else { return nil }
        let candidates = uniqueFiles(in: items)
        guard let index = LyricsSidecarSelectionPolicy.translationTrack(
            forPrimary: existing.name,
            baseName: baseName,
            names: candidates.map(\.name)
        ) else { return nil }
        return candidates[index]
    }

    /// The write view of the same document. Sidecar writeback serializes LRC
    /// or TTML, so a read-only document is never the file that gets replaced:
    /// the save creates `<base>.ttml` (or `.lrc` beside an `.elrc`) next to
    /// it and leaves it untouched. The translated companion is not part of a
    /// save either, so the write view does not carry it.
    static func writeTarget(for target: LyricsSidecarTarget) throws -> LyricsSidecarTarget {
        guard !target.unresolvedCueTrack else { throw EmbeddedMetadataWritebackSourceError.conflict }
        if let path = target.separateWritePath, let fileName = target.separateWriteFileName {
            return LyricsSidecarTarget(
                targetPath: path,
                fileName: fileName,
                containerPath: target.containerPath,
                exists: false,
                existingPath: nil,
                existingSize: nil,
                songBaseName: CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: fileName),
                cueImageBaseName: target.cueImageBaseName
            )
        }
        guard !LyricsSidecarSelectionPolicy.isWritableDocument(fileName: target.fileName) else {
            return target
        }
        let replacement: (targetPath: String, fileName: String)
        if let siblingPath = target.writableSiblingPath {
            replacement = (
                siblingPath,
                LyricsSidecarSelectionPolicy.writableFileName(
                    replacing: target.fileName,
                    baseName: target.songBaseName
                )
            )
        } else if let rewritten = LyricsSidecarSelectionPolicy.writableReplacement(
            targetPath: target.targetPath,
            fileName: target.fileName,
            baseName: target.songBaseName
        ) {
            replacement = rewritten
        } else {
            // Without an address the rewrite can be proved on, refusing is the
            // only answer that cannot destroy the source document.
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        return LyricsSidecarTarget(
            targetPath: replacement.targetPath,
            fileName: replacement.fileName,
            containerPath: target.containerPath,
            exists: false,
            existingPath: nil,
            existingSize: nil,
            songBaseName: target.songBaseName,
            cueImageBaseName: target.cueImageBaseName
        )
    }

    /// All connectors select from the same listing. ID-based and encoded-path sources
    /// supply the upload address for a name; reads still use the listed item's own path.
    static func resolveListing(
        for song: Song, songBase: String, containerPath: String, items: [RemoteFileItem],
        using connector: any MusicSourceConnector, request: LyricsDocumentRequest,
        defaultPath: String? = nil, address: (@Sendable (String) -> String)? = nil
    ) async throws -> LyricsSidecarTarget {
        listingObserver?(song.sourceID, containerPath, items)
        var target: LyricsSidecarTarget
        if song.isCueTrack, let assigned = try await cueTrackTarget(
            for: song, songBase: songBase,
            audioFileName: items.first(where: { $0.path == song.filePath && !$0.isDirectory })?.name,
            containerPath: containerPath, items: items, using: connector
        ) {
            target = assigned
            target.cueImageBaseName = songBase
        } else if song.isCueTrack, let stored = storedCueTrackDocument(for: song, containerPath: containerPath, items: items) {
            target = stored
            target.unresolvedCueTrack = true
        } else {
            let existing = try uniqueExistingItem(baseName: songBase, in: items, request: request)
            target = documentTarget(existing, defaultName: defaultPath.map { ($0 as NSString).lastPathComponent } ?? "\(songBase).lrc",
                baseName: songBase, container: containerPath, items: items,
                documents: song.isCueTrack ? [] : documents(baseName: songBase, in: items))
            if let defaultPath, existing == nil { target.targetPath = defaultPath }
            target.unresolvedCueTrack = song.isCueTrack
        }
        if let address {
            target.targetPath = address(target.fileName)
            target.separateWritePath = target.separateWriteFileName.map(address)
            if !LyricsSidecarSelectionPolicy.isWritableDocument(fileName: target.fileName) {
                target.writableSiblingPath = address(LyricsSidecarSelectionPolicy.writableFileName(
                    replacing: target.fileName, baseName: target.songBaseName
                ))
            }
        }
        return target
    }

    /// A CUE virtual track's own lyric document, chosen by the same
    /// `CueTrackLyricsSidecarPolicy` rules the scanners use, so the editor
    /// reads and writes the file the library plays. Without one, the read view
    /// stays on the image's album-wide `<image>.lrc` (if any) but a save gets
    /// a new per-track file. Nil means the track identity could not be verified.
    private static func cueTrackTarget(
        for song: Song,
        songBase: String,
        audioFileName: String? = nil,
        containerPath: String,
        items: [RemoteFileItem],
        using connector: any MusicSourceConnector
    ) async throws -> LyricsSidecarTarget? {
        guard let cuePath = song.cueSheetPath else { return nil }
        let sheet: RemoteFileItem
        if let listed = items.first(where: { !$0.isDirectory && $0.path == cuePath }) {
            sheet = listed
        } else if (cuePath as NSString).pathExtension.lowercased() == "cue" {
            // A CUE can refer to an image in a subdirectory. The scanner kept
            // the sheet's address even though it isn't among the audio's siblings.
            sheet = RemoteFileItem(name: (cuePath as NSString).lastPathComponent, path: cuePath,
                                   isDirectory: false, size: 0, modifiedDate: nil)
        } else { return nil }
        let cue: CueSheet?
        do {
            if song.isDiscImageTrack {
                let embedded = try await ISOAudioReader.sheet(fileName: sheet.name, size: sheet.size) { offset, length in
                    try await connector.fetchMetadataRange(path: sheet.path, offset: offset, length: length)
                }
                var external: [ISOAlbumMetadataPolicy.Sidecar] = []
                for item in items where !item.isDirectory && (item.name as NSString).pathExtension.lowercased() == "cue"
                    && item.size <= Int64(CueSheetScanCache.maximumSheetBytes) {
                    let data = try await connector.fetchMetadataRange(
                        path: item.path, offset: 0,
                        length: min(max(item.size, 64 * 1024), Int64(CueSheetScanCache.maximumSheetBytes))
                    )
                    if let parsed = CueSheetParser.parse(data: data) {
                        external.append(.init(name: item.name, sheet: parsed))
                    }
                }
                if let embedded {
                    let tagged = try await SACDMetadataXML.loading(
                        into: embedded, imageFileName: sheet.name,
                        files: items.filter { !$0.isDirectory }.map { .init(name: $0.name, path: $0.path, size: $0.size) }
                    ) { file, offset, length in
                        try await connector.fetchMetadataRange(path: file.path, offset: offset, length: length)
                    }
                    cue = ISOAlbumMetadataPolicy.merging(tagged, imageFileName: sheet.name, sidecars: external)
                } else {
                    cue = nil
                }
            } else {
                let limit = Int64(CueSheetScanCache.maximumSheetBytes)
                guard sheet.size <= limit else { return nil }
                let data = try await connector.fetchMetadataRange(
                    path: sheet.path, offset: 0, length: sheet.size > 0 ? sheet.size : limit
                )
                cue = CueSheetParser.parse(data: data)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        let audioName = audioFileName ?? (song.filePath as NSString).lastPathComponent
        guard let cue,
              let cueFile = cue.files.first(where: {
                  (($0.name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent)
                      .caseInsensitiveCompare(audioName) == .orderedSame
              }) ?? (cue.files.count == 1 ? cue.files.first : nil) else {
            return nil
        }
        let tracks = cueFile.tracks
            .filter { $0.type == "AUDIO" && $0.startTime != nil }
            .map { track in
                CueTrackLyricsSidecarPolicy.Track(
                    number: track.number,
                    title: track.title,
                    performer: track.performer ?? cue.performer
                )
            }
        guard let identity = cue.track(
            audioFileName: audioName, startTime: song.isDiscImageTrack ? nil : song.cueStartTime,
            number: song.sacdTrackNumber ?? song.trackNumber, imageTrackKey: song.isoAudioTrack?.key
        ), let track = tracks.first(where: { $0.number == identity.number }) else { return nil }

        let files = uniqueFiles(in: items)
        let candidates = CueTrackLyricsSidecarPolicy.candidateIndices(in: files.map(\.name))
            .map { files[$0] }
        let cueSheetCount = files.filter {
            PrimuseConstants.supportedVirtualTrackExtensions.contains(
                ($0.name as NSString).pathExtension.lowercased()
            )
        }.count
        let assigned = CueTrackLyricsSidecarPolicy.assignments(
            tracks: tracks,
            audioBaseName: songBase,
            cueBaseName: (sheet.name as NSString).deletingPathExtension,
            candidateNames: candidates.map(\.name),
            cueImageCount: max(cueSheetCount, 1)
        )
        if let index = assigned[track.number] {
            let document = candidates[index]
            let baseName = CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: document.name)
            return documentTarget(document, defaultName: document.name, baseName: baseName, container: containerPath, items: items)
        }

        let newFileName = CueTrackLyricsSidecarPolicy.newDocumentFileName(
            for: track,
            audioBaseName: songBase
        )
        // The policy did not give this name to the track, so a file already
        // carrying it belongs to someone else; overwriting it is never right.
        guard !files.contains(where: {
            $0.name.caseInsensitiveCompare(newFileName) == .orderedSame
        }) else {
            throw EmbeddedMetadataWritebackSourceError.conflict
        }
        let album = try uniqueExistingItem(baseName: songBase, in: items, request: .catalog(pinned: nil))
        let baseName = album == nil ? CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: newFileName) : songBase
        return documentTarget(album, defaultName: newFileName, baseName: baseName, container: containerPath,
                              items: items, separateWriteName: album == nil ? nil : newFileName)
    }

    /// The per-track file the scanner recorded, for when the sheet itself
    /// cannot be read right now. It still has to be in the listing.
    private static func storedCueTrackDocument(
        for song: Song,
        containerPath: String,
        items: [RemoteFileItem]
    ) -> LyricsSidecarTarget? {
        guard let reference = song.lyricsFileName,
              CueTrackLyricsSidecarPolicy.referencesTrackDocument(reference, audioPath: song.filePath) else {
            return nil
        }
        let referenceName = (reference as NSString).lastPathComponent
        let matches = items.filter { item in
            !item.isDirectory
                && (item.path == reference
                    || (!reference.contains("/")
                        && item.name.caseInsensitiveCompare(referenceName) == .orderedSame))
        }
        guard matches.count == 1, let document = matches.first else { return nil }
        let baseName = CueTrackLyricsSidecarPolicy.documentBaseName(ofFileName: document.name)
        return documentTarget(document, defaultName: document.name, baseName: baseName, container: containerPath, items: items)
    }

    private static func documentTarget(
        _ document: RemoteFileItem?, defaultName: String, baseName: String, container: String,
        items: [RemoteFileItem], documents: [LyricsSidecarDocument] = [], separateWriteName: String? = nil
    ) -> LyricsSidecarTarget {
        let companion = translationTrackItem(forPrimary: document, baseName: baseName, in: items)
        return LyricsSidecarTarget(
            targetPath: document?.path ?? (container as NSString).appendingPathComponent(defaultName),
            fileName: document?.name ?? defaultName, containerPath: container, exists: document != nil,
            existingPath: document?.path, existingSize: document?.size, songBaseName: baseName,
            translationPath: companion?.path, translationFileName: companion?.name, translationSize: companion?.size,
            separateWritePath: separateWriteName.map { (container as NSString).appendingPathComponent($0) },
            separateWriteFileName: separateWriteName, documents: documents
        )
    }

    private static func preferredTargetPath(for song: Song) -> String {
        let songDirectory = (song.filePath as NSString).deletingLastPathComponent
        let songBase = ((song.filePath as NSString).lastPathComponent as NSString)
            .deletingPathExtension

        if let reference = song.lyricsFileName, !reference.isEmpty {
            let resolvedReference = reference.contains("/")
                ? reference
                : (songDirectory as NSString).appendingPathComponent(reference)
            let referenceDirectory = (resolvedReference as NSString).deletingLastPathComponent
            let referenceName = (resolvedReference as NSString).lastPathComponent
            let referenceBase = (referenceName as NSString).deletingPathExtension
            let referenceExtension = (referenceName as NSString).pathExtension.lowercased()
            // A remembered reference only decides where a *new* document goes,
            // so a read-only extension must not be carried over here either.
            if referenceDirectory == songDirectory,
               referenceBase.caseInsensitiveCompare(songBase) == .orderedSame,
               PrimuseConstants.supportedLyricsExtensions.contains(referenceExtension) {
                return resolvedReference
            }
        }
        return (songDirectory as NSString).appendingPathComponent("\(songBase).lrc")
    }
}

protocol LyricsSidecarTargetResolving: MusicSourceConnector {
    func lyricsSidecarTarget(
        for song: Song,
        request: LyricsDocumentRequest
    ) async throws -> LyricsSidecarTarget
}

extension LyricsSidecarTargetResolving {
    /// The song's current document, honouring the file the listener picked.
    func lyricsSidecarTarget(for song: Song) async throws -> LyricsSidecarTarget {
        try await lyricsSidecarTarget(for: song, request: .current(for: song))
    }
}

extension LyricsDocumentRequest {
    /// The song's current document, with the file the listener picked on the
    /// lyric sources page. A CUE virtual track reads the file assigned to
    /// it, so it has no choice to honour.
    static func current(for song: Song) -> Self {
        .current(pinned: song.isCueTrack
            ? nil
            : LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id))
    }

    static func catalog(for song: Song) -> Self {
        .catalog(pinned: song.isCueTrack
            ? nil
            : LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id))
    }
}

/// A read-only document the listener picked would be saved as a new
/// `.ttml`/`.lrc` beside it, but a file of that name is already there and
/// belongs to the song as another source. Writing would overwrite it.
struct LyricsSidecarReplacementCollision: LocalizedError, Equatable {
    let documentName: String
    let replacementName: String

    var errorDescription: String? {
        String(
            format: String(localized: "lyrics_sources_readonly_collision %@ %@"),
            documentName,
            replacementName
        )
    }
}
