import AVFoundation
import Foundation
import PrimuseKit
import SFBAudioEngine

enum FileMetadataReader {
    struct Metadata {
        var contentMetadata: SongContentMetadata?
        var title: String?
        var artist: String?
        var sourceArtistNames: [String]?
        var albumTitle: String?
        var albumArtist: String?
        var trackNumber: Int?
        var discNumber: Int?
        var year: Int?
        var genre: String?
        var duration: TimeInterval?
        var coverArtData: Data?
        var sampleRate: Int?
        var bitRate: Int?
        var bitDepth: Int?
        /// 音轨的编码（Core Audio 报的 ALAC / AAC…），M4A 靠它分无损与有损。
        var audioCodec: AudioFormat?
        /// FLAC 音频帧里查出的实际位深(16 bit 补零成 24 bit 的记 16)。
        var effectiveBitDepth: Int?
        var replayGainTrackGain: Double?
        var replayGainTrackPeak: Double?
        var replayGainAlbumGain: Double?
        var replayGainAlbumPeak: Double?
        var lyricsText: String?
        var lyricsLanguageCode: String?
        var translatedLyricsText: String?
        var translatedLyricsLanguageCode: String?
        var languageTaggedLyrics: [String: String] = [:]
        var languageTaggedTranslations: [String: String] = [:]
        /// 文件里同一首歌的原文歌词不止一份时按先后都记下，`lyricsText` 是按设置挑出来的那份
        /// （见 `EmbeddedLyricsVariantPolicy`）。只读到一份时可以是空的。
        var lyricsVariants: [EmbeddedLyricsVariant] = []
        var embeddedLyricFields: [EmbeddedLyricField] = []

        mutating func mergeLyricFields(_ fields: [EmbeddedLyricField]) {
            EmbeddedLyricField.merge(fields, into: &embeddedLyricFields)
        }

        mutating func includeLyricTracks(_ fields: [EmbeddedLyricField]) {
            guard !fields.isEmpty else { return }
            FileMetadataReader.apply(EmbeddedTagMetadataParser.metadata(fromLyricFields: fields), to: &self)
        }

        mutating func includeMediaTracks(_ inventory: EmbeddedMediaTrackInventory?) {
            guard let inventory else { return }
            var content = contentMetadata ?? SongContentMetadata()
            content.embeddedMediaTracks = inventory
            contentMetadata = content
        }

        /// 原文不止一份时的全貌，存下来以后改了设置不用重读文件（见 `EmbeddedLyricsAlternatives`）。
        var embeddedLyricsAlternatives: EmbeddedLyricsAlternatives? {
            let record = EmbeddedLyricsAlternatives(
                variants: lyricsVariants,
                lyricsLanguageCode: lyricsLanguageCode,
                translatedLyricsText: translatedLyricsText,
                translatedLyricsLanguageCode: translatedLyricsLanguageCode,
                languageTaggedLyrics: languageTaggedLyrics,
                languageTaggedTranslations: languageTaggedTranslations,
                fields: embeddedLyricFields.isEmpty ? nil : embeddedLyricFields
            )
            return record.hasSourceFields ? record : nil
        }

        /// 按记下的全貌、用这一档重挑原文，译文字段照旧。
        static func embeddedLyrics(
            from alternatives: EmbeddedLyricsAlternatives,
            priority: EmbeddedLyricsVariantPriority
        ) -> Metadata? {
            guard let chosen = EmbeddedLyricsVariantPolicy.preferred(
                in: alternatives.variants,
                priority: priority
            ) else { return nil }
            var metadata = Metadata()
            metadata.lyricsText = chosen.text
            metadata.lyricsLanguageCode = chosen.languageCode ?? alternatives.lyricsLanguageCode
            metadata.translatedLyricsText = alternatives.translatedLyricsText
            metadata.translatedLyricsLanguageCode = alternatives.translatedLyricsLanguageCode
            metadata.languageTaggedLyrics = alternatives.languageTaggedLyrics
            metadata.languageTaggedTranslations = alternatives.languageTaggedTranslations
            metadata.embeddedLyricFields = alternatives.fields ?? []
            metadata.lyricsVariants = alternatives.variants
            return metadata
        }

        /// 另一路读到的原文歌词并进来。这一路还没有时取那一路的；那一路看到的原文份数更多
        /// （系统读取常常只交出同名字段里的一个、一帧 USLT），按那一路挑出来的为准。
        mutating func mergeEmbeddedLyrics(
            _ text: String?,
            languageCode: String?,
            variants: [EmbeddedLyricsVariant],
            preferringIncomingOrder: Bool = true
        ) {
            if let chosen = EmbeddedLyricsVariantPolicy.merge(text, languageCode: languageCode, variants: variants,
                current: lyricsText, currentLanguage: lyricsLanguageCode, into: &lyricsVariants, preferringIncomingOrder: preferringIncomingOrder) {
                lyricsText = chosen.text
                lyricsLanguageCode = chosen.languageCode ?? (text == chosen.text ? languageCode : lyricsLanguageCode)
            }
        }

        mutating func repairAlbumTitle() {
            albumTitle = MediaMetadataTextRepair.repairedAlbumTitle(
                albumTitle, artist: artist, albumArtist: albumArtist
            )
        }

        mutating func applyAudioProperties(sampleRate: Double? = nil, bitRateKbps: Double? = nil) {
            if let rate = sampleRate?.finiteInt(), rate > 0 {
                self.sampleRate = rate
            }
            if let rate = bitRateKbps?.finiteInt(), rate > 0 {
                bitRate = rate
            }
        }

        var hasDescriptiveMetadata: Bool {
            func hasText(_ value: String?) -> Bool {
                value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            return contentMetadata?.hasValues == true
                || hasText(title)
                || hasText(artist)
                || hasText(albumTitle)
                || hasText(albumArtist)
                || trackNumber != nil
                || discNumber != nil
                || year != nil
                || hasText(genre)
                || coverArtData?.isEmpty == false
                || replayGainTrackGain != nil
                || replayGainTrackPeak != nil
                || replayGainAlbumGain != nil
                || replayGainAlbumPeak != nil
                || hasText(lyricsText)
                || hasText(translatedLyricsText)
                || !languageTaggedLyrics.isEmpty
                || !languageTaggedTranslations.isEmpty
                || !embeddedLyricFields.isEmpty
        }

        var hasTechnicalProperties: Bool {
            duration?.isFinite == true && (duration ?? 0) > 0
                || (sampleRate ?? 0) > 0
                || (bitRate ?? 0) > 0
                || (bitDepth ?? 0) > 0
        }

        mutating func fillMissing(from fallback: Metadata, preferringIncomingLyricOrder: Bool = true) {
            contentMetadata = contentMetadata?.fillingMissing(from: fallback.contentMetadata) ?? fallback.contentMetadata
            title = title ?? fallback.title
            artist = artist ?? fallback.artist
            sourceArtistNames = sourceArtistNames ?? fallback.sourceArtistNames
            if let sourceArtistNames, sourceArtistNames.count > 1 {
                artist = sourceArtistNames.joined(separator: "; ")
            }
            albumTitle = albumTitle ?? fallback.albumTitle
            albumArtist = albumArtist ?? fallback.albumArtist
            trackNumber = trackNumber ?? fallback.trackNumber
            discNumber = discNumber ?? fallback.discNumber
            year = year ?? fallback.year
            genre = genre ?? fallback.genre
            if !(duration?.isFinite == true && (duration ?? 0) > 0) {
                duration = fallback.duration
            }
            coverArtData = coverArtData ?? fallback.coverArtData
            if (sampleRate ?? 0) <= 0 { sampleRate = fallback.sampleRate }
            if (bitRate ?? 0) <= 0 { bitRate = fallback.bitRate }
            if (bitDepth ?? 0) <= 0 { bitDepth = fallback.bitDepth }
            audioCodec = audioCodec ?? fallback.audioCodec
            effectiveBitDepth = effectiveBitDepth ?? fallback.effectiveBitDepth
            replayGainTrackGain = replayGainTrackGain ?? fallback.replayGainTrackGain
            replayGainTrackPeak = replayGainTrackPeak ?? fallback.replayGainTrackPeak
            replayGainAlbumGain = replayGainAlbumGain ?? fallback.replayGainAlbumGain
            replayGainAlbumPeak = replayGainAlbumPeak ?? fallback.replayGainAlbumPeak
            mergeLyricFields(fallback.embeddedLyricFields)
            if lyricsText.map(TextEncodingRepair.requiresRawByteVerification) == true, let verified = fallback.lyricsText {
                lyricsText = verified
                lyricsLanguageCode = fallback.lyricsLanguageCode
                lyricsVariants = fallback.lyricsVariants
            } else {
                mergeEmbeddedLyrics(fallback.lyricsText, languageCode: fallback.lyricsLanguageCode, variants: fallback.lyricsVariants,
                                    preferringIncomingOrder: preferringIncomingLyricOrder)
            }
            let shouldReplaceTranslation = translatedLyricsText == nil
                || translatedLyricsText.map(TextEncodingRepair.requiresRawByteVerification) == true
            if shouldReplaceTranslation,
               let fallbackTranslation = fallback.translatedLyricsText {
                translatedLyricsText = fallbackTranslation
                translatedLyricsLanguageCode = fallback.translatedLyricsLanguageCode
            } else if translatedLyricsText == fallback.translatedLyricsText,
                      translatedLyricsLanguageCode == nil {
                translatedLyricsLanguageCode = fallback.translatedLyricsLanguageCode
            }
            languageTaggedLyrics.merge(fallback.languageTaggedLyrics) { current, _ in current }
            languageTaggedTranslations.merge(fallback.languageTaggedTranslations) { current, _ in
                current
            }
        }
    }

    /// Builds the lyric document once, then attaches every authored embedded
    /// translation without placing it in the machine-translation cache. A
    /// dedicated translation field is preferred over language-qualified
    /// alternates; bilingual LRC detected in the original body remains the
    /// fallback for rows that the dedicated field does not cover.
    static func parsedEmbeddedLyrics(
        from embedded: FileMetadataReader.Metadata
    ) -> [LyricLine]? {
        guard let originalText = embedded.lyricsText else { return nil }
        var lines = LyricsContentParser.parseText(originalText)
        guard !lines.isEmpty else { return nil }

        let sourceLanguageCode = embedded.lyricsLanguageCode
            ?? embedded.languageTaggedLyrics.first(where: {
                $0.value == originalText
            })?.key
        if let sourceLanguageCode,
           LyricTranslationGroupingPolicy.declaredLanguageCode(
               in: lines.first?.metadataLines ?? []
           ) == nil {
            var metadataLines = lines[0].metadataLines ?? []
            metadataLines.append("[la:\(sourceLanguageCode)]")
            lines[0].metadataLines = metadataLines
        }

        struct TranslationDocument {
            let text: String
            let languageCode: String?
            let makePreferred: Bool
        }
        var translationDocuments: [TranslationDocument] = []
        var seenDocuments: Set<String> = []

        func appendTranslation(
            _ text: String?,
            languageCode: String?,
            makePreferred: Bool
        ) {
            guard let text else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != originalText else { return }
            let normalizedLanguage = languageCode?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            let identity = normalizedLanguage + "\u{0}" + trimmed
            guard seenDocuments.insert(identity).inserted else { return }
            translationDocuments.append(
                TranslationDocument(
                    text: trimmed,
                    languageCode: languageCode,
                    makePreferred: makePreferred
                )
            )
        }

        let explicitTranslationLanguage = embedded.translatedLyricsLanguageCode
            ?? embedded.languageTaggedTranslations.first(where: {
                $0.value == embedded.translatedLyricsText
            })?.key
        appendTranslation(
            embedded.translatedLyricsText,
            languageCode: explicitTranslationLanguage,
            makePreferred: true
        )
        let taggedTranslations = embedded.languageTaggedTranslations.sorted(by: {
            $0.key < $1.key
        })
        let prefersOnlyTaggedTranslation = embedded.translatedLyricsText == nil
            && taggedTranslations.count == 1
        for (languageCode, text) in taggedTranslations {
            appendTranslation(
                text,
                languageCode: languageCode,
                makePreferred: prefersOnlyTaggedTranslation
            )
        }
        let taggedLyricAlternates = embedded.languageTaggedLyrics
            .sorted(by: { $0.key < $1.key })
            .filter { entry in
                entry.key.caseInsensitiveCompare(sourceLanguageCode ?? "") != .orderedSame
            }
        for (languageCode, text) in taggedLyricAlternates {
            appendTranslation(
                text,
                languageCode: languageCode,
                // An alternate language-tagged original (notably a second
                // unmarked ID3 USLT) may be a duet or romanization rather than
                // a translation. Retain it for exact target-language lookup,
                // but never make it the editor/presentation default.
                makePreferred: false
            )
        }

        for document in translationDocuments {
            let translatedLines = LyricsContentParser.parseText(
                document.text,
                options: .literal
            )
            guard !translatedLines.isEmpty else { continue }
            lines = LyricManualTranslationPolicy.merging(
                originalLines: lines,
                translatedLines: translatedLines,
                translationLanguageCode: document.languageCode,
                source: .embeddedField,
                makePreferred: document.makePreferred
            )
        }
        let readings = embedded.embeddedLyricFields.filter { $0.role == .romanization }
        let readingLanguage = sourceLanguageCode ?? LyricTranslationGroupingPolicy.declaredLanguageCode(in: lines.first?.metadataLines ?? [])
        let primaryLanguage = readingLanguage?.split(separator: "-").first
        func readingRank(_ field: EmbeddedLyricField) -> Int {
            if field.languageCode == readingLanguage { return 0 }
            if let primaryLanguage, field.languageCode?.split(separator: "-").first == primaryLanguage { return 1 }
            return field.languageCode == nil ? 2 : 3
        }
        for field in embedded.embeddedLyricFields where field.role == .translation {
            var field = field
            if field.languageCode == nil, field.text == embedded.translatedLyricsText { field.languageCode = explicitTranslationLanguage }
            lines = LyricManualTranslationPolicy.mergingEmbeddedField(field, into: lines)
        }
        let readingsByRank = Dictionary(grouping: readings, by: readingRank)
        for rank in 0...3 {
            for field in readingsByRank[rank] ?? [] {
                lines = LyricManualTranslationPolicy.mergingEmbeddedField(field, into: lines)
            }
        }
        // 播放页的来源标签按这一笔写「内嵌歌词」(#357)。
        return LyricsDocumentSource.embedded.stamped(lines)
    }

    /// Reads metadata from an audio file using AVFoundation.
    static func read(from url: URL) async -> Metadata {
        let asset = AVURLAsset(url: url)
        var metadata = await read(from: asset)
        let signaturePrefix = readPrefix(from: url, byteCount: 64 * 1024)
        let fileExtension = RemoteMetadataInspectionPolicy.parserFileExtension(
            declaredFileExtension: url.pathExtension,
            signature: AudioFileSignaturePolicy.inspect(signaturePrefix)
        )

        let metadataFile = readISOBaseMediaMetadataFile(
            from: url,
            fileExtension: fileExtension
        )
        if let metadataFile {
            applyISOBaseMediaLyricsFallback(
                to: &metadata,
                data: metadataFile,
                fileExtension: fileExtension
            )
            applyISOBaseMediaReplayGainFallback(
                to: &metadata,
                data: metadataFile,
                fileExtension: fileExtension
            )
        }

        let id3Head = readID3FallbackData(from: url)
        applyID3Fallback(to: &metadata, data: id3Head)
        var containerTail: Data?
        let flacHead = readFLACMetadataPrefix(from: url, fileExtension: fileExtension)
        applyFLACFallback(to: &metadata, data: flacHead, fileExtension: fileExtension)
        if ["flac", "wav", "wave", "bwf", "aiff", "aif", "aifc", "dff"].contains(fileExtension)
            || (id3TagByteCount(in: signaturePrefix) ?? 0) > ISOBaseMediaRangeReader.maximumMetadataByteCount,
           let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd() {
                let fetch: @Sendable (Int64, Int64) async throws -> Data = { offset, length in
                    try handle.seek(toOffset: UInt64(offset))
                    return try handle.read(upToCount: Int(length)) ?? Data()
                }
                if fileExtension == "flac", let tags = try? await flacTagsBeyondHead(flacHead, fileSize: Int64(clamping: size), fetch: fetch) {
                    applyFLACFallback(to: &metadata, data: tags, fileExtension: fileExtension)
                } else if let tag = try? await id3LyricsBeyondHead(signaturePrefix, fileSize: Int64(clamping: size), fetch: fetch) {
                    applyID3Fallback(to: &metadata, data: tag)
                } else if fileExtension != "flac", let chunks = try? await EmbeddedTagMetadataParser.waveMetadataFile(
                    head: signaturePrefix, fileSize: Int64(clamping: size), fetch: fetch
                ) {
                    applyContainerTagFallback(to: &metadata, headData: signaturePrefix, tailData: chunks, fileExtension: fileExtension)
                }
            }
        }
        applyWAVEFallback(
            to: &metadata,
            data: readPrefix(from: url, byteCount: waveHeaderReadLimit),
            fileExtension: fileExtension
        )
        applyMPEGFrameFallback(
            to: &metadata,
            data: readPrefix(from: url, byteCount: mpegHeaderReadLimit),
            fileExtension: fileExtension
        )
        applyADTSFileDuration(to: &metadata, url: url, fileExtension: fileExtension)
        if fileExtension == "dsf", let offset = EmbeddedTagMetadataParser.dsfMetadataOffset(in: signaturePrefix),
           let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if (try? handle.seek(toOffset: UInt64(offset))) != nil,
               let header = try? handle.read(upToCount: 10), let length = id3TagByteCount(in: header),
               length <= ISOBaseMediaRangeReader.maximumMetadataByteCount,
               (try? handle.seek(toOffset: UInt64(offset))) != nil, let tag = try? handle.read(upToCount: length) {
                applyID3Fallback(to: &metadata, data: tag)
            }
        } else if fileExtension == "mp3" {
            let tail = readExpandableContainerTail(from: url, fileExtension: fileExtension)
            containerTail = tail
            let head = id3TagByteCount(in: id3Head) != nil ? id3Head : signaturePrefix
            if let parsed = EmbeddedTagMetadataParser.parse(head: head, tail: tail, fileExtension: fileExtension) {
                apply(parsed, to: &metadata)
            }
        } else if boundedContainerTagExtensions.contains(fileExtension)
            || id3ContainerTagExtensions.contains(fileExtension)
            || genericEOFTagExtensions.contains(fileExtension) {
            let head = readExpandableContainerHead(
                from: url,
                fileExtension: fileExtension
            )
            let tail = apeTailTagExtensions.contains(fileExtension)
                || id3ContainerTagExtensions.contains(fileExtension)
                || genericEOFTagExtensions.contains(fileExtension)
                ? readExpandableContainerTail(
                    from: url,
                    fileExtension: fileExtension
                )
                : nil
            containerTail = tail
            applyContainerTagFallback(
                to: &metadata,
                headData: head,
                tailData: tail,
                fileExtension: fileExtension
            )
        }
        applySFBAudioFallback(to: &metadata, url: url, fileExtension: fileExtension)
        if let container = AudioFormat.from(fileExtension: fileExtension),
           streamHeaderContainers.contains(container) {
            applyStreamHeaderFallback(
                to: &metadata,
                data: container == .dsf ? signaturePrefix : readPrefix(from: url, byteCount: streamHeaderReadLimit),
                fileExtension: fileExtension
            )
        }
        if fileExtension.lowercased() == "flac", let declared = metadata.bitDepth, declared > 16 {
            metadata.effectiveBitDepth = readFLACEffectiveBitDepth(from: url, declaredBitDepth: declared)
        }
        applyTrackerModuleDuration(to: &metadata, url: url)
        await applyFFmpegContainerFallback(
            to: &metadata,
            url: url,
            fileExtension: fileExtension
        )
        metadata.includeLyricTracks(await EmbeddedMediaLyricReader.local(at: url, fileExtension: fileExtension, metadataFile: metadataFile))
        if metadata.contentMetadata?.embeddedMediaTracks == nil, EmbeddedMediaTrackInventory.supports(fileExtension: fileExtension) {
            metadata.includeMediaTracks(await EmbeddedMediaTrackInventory.inspect(at: url, fileExtension: fileExtension))
        }
        if metadataFile != nil || additionalTagExtensions.contains(fileExtension), let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), let fields = try? await additionalTagFields(
                extension: fileExtension, head: signaturePrefix, tail: containerTail, fileSize: Int64(clamping: size), fetch: { offset, length in
                    try handle.seek(toOffset: UInt64(offset))
                    return try handle.read(upToCount: Int(length)) ?? Data()
                }) { metadata.includeLyricTracks(fields) }
        }

        if metadata.contentMetadata?.artistCredits == nil, metadata.hasTechnicalProperties,
           let format = AudioFormat.from(fileExtension: fileExtension), TrackArtistCredit.taggedFormats.contains(format) {
            var content = metadata.contentMetadata ?? SongContentMetadata()
            content.artistCredits = []
            metadata.contentMetadata = content
        }

        // 注意: 不在这里用 url filename 兜底 title。
        // 调用方 (MetadataService) 自己决定 fallback 名 (走原始 NAS 文件名),
        // 这里要保持 metadata.title == nil 真实反映「文件里没有 TIT2」。
        // 否则 cache 内 sanitized 文件名 (如 "_music_xxx") 会被当成嵌入标题,
        // 污染 scrape 查询和 UI 预览。
        metadata.repairAlbumTitle()
        return metadata
    }

    /// For URLs only AVFoundation can open, such as the iOS media library's
    /// `ipod-library://` assets: the byte-level fallbacks need a real file.
    static func readAssetMetadata(at url: URL) async -> Metadata {
        await read(from: AVURLAsset(url: url))
    }

    /// Reads a bounded remote-file prefix directly from memory. The previous
    /// implementation wrote every prefix to a temporary file solely because
    /// `AVURLAsset` needs a URL. A custom resource loader gives AVFoundation
    /// the same random-access view without generating whole-library disk I/O.
    /// `Data` is copy-on-write, so the loader borrows the caller's storage;
    /// only individual AVFoundation byte-range responses are materialized.
    static func read(
        from data: Data,
        fileExtension: String,
        id3TailData: Data? = nil
    ) async -> Metadata {
        guard !data.isEmpty else { return Metadata() }
        let metadata = await readAssetMetadata(from: data, fileExtension: fileExtension)
        return applyingRangeFallbacks(to: metadata, data: data,
                                      fileExtension: fileExtension, id3TailData: id3TailData)
    }

    /// An on-demand source listing needs both the leading and trailing tags even if the first one has lyrics.
    static func readLyricTags(fileSize: Int64, fileExtension: String, head supplied: Data?,
                              fetch: @escaping (Int64, Int64) async throws -> Data) async throws -> Metadata {
        let firstCount = Int64(RemoteMetadataReadPolicy.initialHeadByteCount)
        var head: Data
        if let supplied { head = supplied }
        else { head = try await fetch(0, fileSize > 0 ? min(firstCount, fileSize) : firstCount) }
        let ext = RemoteMetadataInspectionPolicy.parserFileExtension(
            declaredFileExtension: fileExtension, signature: AudioFileSignaturePolicy.inspect(head)
        )
        let session = RangeReadSession()
        if ext == "flac", let tags = try await flacTagsBeyondHead(head, fileSize: fileSize, fetch: fetch) {
            return await session.read(from: tags, fileExtension: ext)
        }
        let strategy = RemoteMetadataInspectionPolicy.tailStrategy(fileExtension: ext, isExplicitReread: true)
        if strategy == .isoBaseMedia, fileSize > 0 {
            let tags: Data?
            if supplied != nil { tags = head }
            else { tags = try await ISOBaseMediaRangeReader.read(head: head, fileSize: fileSize, fetch: fetch) }
            if let tags {
                var metadata = await session.read(from: tags, fileExtension: ext)
                let fields = try await mediaLyricFields(extension: ext, head: supplied == nil ? head : Data(),
                                                        metadataFile: tags, fileSize: fileSize, fetch: fetch)
                metadata.includeLyricTracks(fields)
                return metadata
            }
        }
        if ["mka", "mkv", "webm", "weba", "asf", "wma", "caf", "au", "snd", "rf64", "bw64", "w64"].contains(ext) {
            var metadata = await session.read(from: head, fileExtension: ext)
            let fields = try await mediaLyricFields(extension: ext, head: head, metadataFile: head, fileSize: fileSize, fetch: fetch)
            metadata.includeLyricTracks(fields)
            return metadata
        }
        var extraID3: Data?
        if oggExtensions.contains(ext), fileSize > 0 {
            var metadata = await session.read(from: head, fileExtension: ext)
            let fields = try await additionalTagFields(extension: ext, head: head, tail: nil, fileSize: fileSize, fetch: fetch)
            metadata.includeLyricTracks(fields)
            return metadata
        }
        if let size = EmbeddedTagMetadataParser.id3TagByteCount(in: head), size > head.count {
            extraID3 = try await id3LyricsBeyondHead(head, fileSize: fileSize, fetch: fetch)
        }
        if extraID3 == nil, let size = EmbeddedTagMetadataParser.id3TagByteCount(in: head), size >= head.count,
           size <= ISOBaseMediaRangeReader.maximumMetadataByteCount {
            let desired = size + (strategy == .mp3ID3 ? 8192 : 0)
            let end = fileSize > 0 ? min(Int(clamping: fileSize), desired) : size
            if end > head.count { head = try await RemoteMetadataReadPolicy.extendingHead(head, to: end, fetch: fetch) }
        }
        while let size = EmbeddedTagMetadataParser.expandedHeadReadSize(fileSize: fileSize, currentData: head, fileExtension: ext) {
            let expanded = try await RemoteMetadataReadPolicy.extendingHead(head, to: size, fetch: fetch)
            guard expanded.count > head.count else { throw URLError(.badServerResponse) }
            head = expanded
        }
        if strategy == .dsfOffset, let offset = EmbeddedTagMetadataParser.dsfMetadataOffset(in: head),
           fileSize >= 10, offset <= fileSize - 10 {
            let header = try await fetch(offset, 10)
            if let size = EmbeddedTagMetadataParser.id3TagByteCount(in: header), size <= ISOBaseMediaRangeReader.maximumMetadataByteCount,
               Int64(size) <= fileSize - offset {
                let tag = try await fetch(offset, Int64(size))
                return await session.read(from: head, fileExtension: ext, id3TailData: tag)
            }
        }
        if let chunks = try await EmbeddedTagMetadataParser.waveMetadataFile(head: head, fileSize: fileSize, fetch: fetch) {
            return await session.read(from: head, fileExtension: ext, id3TailData: chunks)
        }
        guard fileSize <= 0 || Int64(head.count) < fileSize else {
            var metadata = await session.read(from: head, fileExtension: ext, id3TailData: head)
            metadata.includeLyricTracks(try await additionalTagFields(extension: ext, head: head, tail: head, fileSize: fileSize, fetch: fetch))
            return metadata
        }
        let tailCount = Int64(RemoteMetadataReadPolicy.initialContainerTailByteCount)
        let length = fileSize > 0 ? min(fileSize, tailCount) : tailCount
        func suffix(_ count: Int64) async throws -> Data {
            try await fetch(fileSize > 0 ? fileSize - count : -count, count)
        }
        var tail = try await suffix(length)
        while let size = EmbeddedTagMetadataParser.expandedTailReadSize(fileSize: fileSize, currentData: tail, fileExtension: ext) {
            let expanded = try await suffix(Int64(size))
            guard expanded.count > tail.count else { throw URLError(.badServerResponse) }
            tail = expanded
        }
        var metadata = await session.read(from: head, fileExtension: ext, id3TailData: tail)
        metadata.includeLyricTracks(try await additionalTagFields(extension: ext, head: head, tail: tail, fileSize: fileSize, fetch: fetch))
        if let extraID3 {
            var leading = await session.read(from: extraID3, fileExtension: ext)
            leading.fillMissing(from: metadata)
            metadata = leading
        }
        return metadata
    }

    static func mediaLyricFields(extension ext: String, head: Data, metadataFile: Data, tail: Data? = nil, fileSize: Int64,
                                 fetch: @escaping (Int64, Int64) async throws -> Data) async throws -> [EmbeddedLyricField] {
        if ["mka", "mkv", "webm", "weba"].contains(ext) {
            return try await EmbeddedMediaLyricReader.matroska(head: head, fileSize: fileSize, fetch: fetch)
        }
        guard fileSize > 0 else { return [] }
        var fields: [EmbeddedLyricField] = []
        if isoBaseMediaExtensions.contains(ext) {
            fields = (try? await EmbeddedMediaLyricReader.isoTracks(metadataFile: metadataFile, fileSize: fileSize, fetch: fetch)) ?? []
        }
        fields += (try? await additionalTagFields(extension: ext, head: head, tail: tail, fileSize: fileSize, fetch: fetch)) ?? []
        try Task.checkCancellation()
        return fields
    }

    private static let oggExtensions: Set<String> = ["ogg", "oga", "opus", "spx", "speex"]
    private static let additionalTagExtensions = oggExtensions.union([
        "mp3", "mp1", "mp2", "mpa", "m2a", "ape", "wv", "mpc", "mpp", "tta", "tak", "dts", "ac3", "wma", "asf",
        "caf", "au", "snd", "w64", "rf64", "bw64"
    ])

    private static func additionalTagFields(extension ext: String, head: Data, tail: Data?, fileSize: Int64,
                                            fetch: @escaping (Int64, Int64) async throws -> Data) async throws -> [EmbeddedLyricField] {
        if ["asf", "wma"].contains(ext) {
            return try await EmbeddedTagMetadataParser.topLevelASFXMP(head: head, fileSize: fileSize, fetch: fetch)
        }
        if isoBaseMediaExtensions.contains(ext) {
            return try await ISOBaseMediaLyricsParser.topLevelXMP(head: head, fileSize: fileSize, fetch: fetch)
        }
        guard additionalTagExtensions.contains(ext) else { return [] }
        if let format = AudioFormat.from(fileExtension: ext), AudioChunkLyricReader.supports(format) {
            return try await AudioChunkLyricReader.fields(head: head, fileSize: fileSize, fetch: fetch)
        }
        return try await EmbeddedTagMetadataParser.rangedCommentLyrics(head: head, tail: tail, fileSize: fileSize,
                                                                       fileExtension: ext, fetch: fetch)
    }

    private struct TagRanges {
        let head: Data
        let fileSize: Int64
        let fetch: (Int64, Int64) async throws -> Data

        func read(_ offset: Int64, _ length: Int) async throws -> Data {
            guard offset >= 0, offset <= fileSize - Int64(length) else { throw URLError(.cannotParseResponse) }
            let cachedCount = min(length, max(0, head.count - Int(offset)))
            var bytes = cachedCount == 0 ? Data() : head.subdata(in: Int(offset)..<(Int(offset) + cachedCount))
            while bytes.count < length {
                try Task.checkCancellation()
                let missing = length - bytes.count
                let part = try await fetch(offset + Int64(bytes.count), Int64(missing))
                guard !part.isEmpty, part.count <= missing else { throw URLError(.badServerResponse) }
                bytes.append(part)
            }
            return bytes
        }
    }

    /// Rebuild a readable ID3 prefix from lyric-bearing frames beyond a large APIC. Its audio probe retains the MPEG clock for SYLT.
    static func id3LyricsBeyondHead(_ head: Data, fileSize: Int64,
                                    fetch: @escaping (Int64, Int64) async throws -> Data) async throws -> Data? {
        guard let end = EmbeddedTagMetadataParser.id3TagByteCount(in: head), end > head.count, fileSize >= end,
              head[5] == 0, (2...4).contains(head[3]) else { return nil }
        let ranges = TagRanges(head: head, fileSize: fileSize, fetch: fetch)
        let version = head[3]
        let headerSize = version == 2 ? 6 : 10
        let nameSize = version == 2 ? 3 : 4
        let names: Set<String> = ["ULT", "SLT", "TXX", "COM", "GEO", "USLT", "SYLT", "TXXX", "COMM", "GEOB", "PRIV"]
        var body = Data()
        var offset = 10
        while offset <= end - headerSize {
            let header = try await ranges.read(Int64(offset), headerSize)
            if header.first == 0 { break }
            let lengthBytes = header[nameSize..<(version == 2 ? 6 : 8)]
            if version == 4, lengthBytes.contains(where: { $0 >= 128 }) { return nil }
            let length = lengthBytes.reduce(0) { ($0 << (version == 4 ? 7 : 8)) | Int($1) }
            let start = offset + headerSize
            guard length <= end - start else { return nil }
            let name = String(decoding: header.prefix(nameSize), as: UTF8.self)
            if names.contains(name), length <= ISOBaseMediaRangeReader.maximumMetadataByteCount - body.count - headerSize {
                body += header
                body += try await ranges.read(Int64(start), length)
            }
            offset = start + length
        }
        guard !body.isEmpty else { return nil }
        var tag = Data(head.prefix(6))
        tag += Data((0..<4).reversed().map { UInt8((body.count >> ($0 * 7)) & 127) })
        tag += body
        tag += try await ranges.read(Int64(end), min(8192, Int(clamping: fileSize - Int64(end))))
        return tag
    }

    /// A large picture or padding can precede the lyrics. Walk block headers and fetch only comments and STREAMINFO.
    static func flacTagsBeyondHead(_ head: Data, fileSize: Int64,
                                   fetch: @escaping (Int64, Int64) async throws -> Data) async throws -> Data? {
        guard fileSize > head.count else { return nil }
        let ranges = TagRanges(head: head, fileSize: fileSize, fetch: fetch)
        var offset = Int64(EmbeddedTagMetadataParser.id3TagByteCount(in: head) ?? 0)
        let magic = Data("fLaC".utf8)
        guard try await ranges.read(offset, 4) == magic else { return nil }
        offset += 4
        var blocks: [Data] = []
        var foundNewComment = false
        while offset <= fileSize - 4 {
            let header = try await ranges.read(offset, 4)
            let type = header[0] & 127
            let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            let end = offset + 4 + Int64(length)
            guard end <= fileSize, type < 127 else { return nil }
            if type == 0 || type == 4 {
                var block = header
                block[0] = type
                block += try await ranges.read(offset + 4, length)
                blocks.append(block)
                if type == 4, end > Int64(head.count) { foundNewComment = true }
            }
            if header[0] & 128 != 0 {
                guard foundNewComment, !blocks.isEmpty else { return nil }
                blocks[blocks.count - 1][0] |= 128
                return blocks.reduce(into: magic) { $0 += $1 }
            }
            offset = end
        }
        return nil
    }

    /// Scoped to one song so a suffix probe can reuse AVFoundation's prefix
    /// result without retaining bytes across songs or hiding changed content.
    actor RangeReadSession {
        private var cachedData: Data?
        private var cachedExtension: String?
        private var cachedMetadata: Metadata?
        private var cachedCompleteFLAC = false

        func read(from data: Data, fileExtension: String, id3TailData: Data? = nil) async -> Metadata {
            guard !data.isEmpty else { return Metadata() }
            // Legacy FLAC files can also carry ID3 tails. Keep their original
            // AVFoundation/native merge precedence independently of the cache.
            if id3TailData != nil, fileExtension.lowercased() == "flac" {
                return await FileMetadataReader.read(from: data, fileExtension: fileExtension,
                                                     id3TailData: id3TailData)
            }
            let metadata: Metadata
            if cachedData == data, cachedExtension == fileExtension, let cachedMetadata {
                metadata = cachedMetadata
            } else if let native = completeFLACMetadata(from: data, fileExtension: fileExtension) {
                metadata = native
                cachedData = data
                cachedExtension = fileExtension
                cachedMetadata = metadata
                cachedCompleteFLAC = true
            } else if let native = completeMP3Metadata(from: data, fileExtension: fileExtension)
                        ?? completeISOBaseMediaMetadata(from: data, fileExtension: fileExtension) {
                // 标签、封面、歌词由下面的 applyingRangeFallbacks 照常从字节里读。
                metadata = native
                cachedData = data
                cachedExtension = fileExtension
                cachedMetadata = metadata
                cachedCompleteFLAC = false
            } else {
                metadata = await readAssetMetadata(from: data, fileExtension: fileExtension)
                cachedData = data
                cachedExtension = fileExtension
                cachedMetadata = metadata
                cachedCompleteFLAC = false
            }
            return applyingRangeFallbacks(to: metadata, data: data,
                                          fileExtension: fileExtension, id3TailData: id3TailData,
                                          flacAlreadyParsed: cachedCompleteFLAC)
        }
    }

    private static func readAssetMetadata(from data: Data, fileExtension: String) async -> Metadata {
        guard !data.isEmpty, !Task.isCancelled else { return Metadata() }
        let loader = InMemoryAudioAssetLoader(
            data: data,
            contentType: AudioFormat.from(fileExtension: fileExtension)?.avPlayerContentType
        )
        let asset = loader.makeAsset(fileExtension: fileExtension)
        let metadata = await read(from: asset)
        // AVAssetResourceLoader does not retain its delegate.
        withExtendedLifetime(loader) {}
        return metadata
    }

    /// Complete FLAC metadata already describes the audio and tags. Avoid
    /// opening an AVAsset for each remote prefix; unusual or incomplete files
    /// retain the AVFoundation fallback. Bitrate requires the full file size,
    /// which the backfill service supplies after parsing the bounded prefix.
    static func completeFLACMetadata(from data: Data, fileExtension: String) -> Metadata? {
        guard fileExtension.lowercased() == "flac",
              data.starts(with: Data("fLaC".utf8)) else { return nil }
        var cursor = 4
        var hasComments = false
        var hasPicture = false
        var complete = false
        while cursor + 4 <= data.count {
            let header = data[cursor]
            let type = header & 0x7F
            let length = readUInt24BE(data, at: cursor + 1)
            let start = cursor + 4
            guard length <= data.count - start else { return nil }
            let end = start + length
            if cursor == 4 {
                guard type == 0, length == 34 else { return nil }
                let minimum = Int(data[start]) << 8 | Int(data[start + 1])
                let maximum = Int(data[start + 2]) << 8 | Int(data[start + 3])
                guard minimum >= 16, maximum >= minimum else { return nil }
            } else {
                switch type {
                case 1: break
                case 3:
                    guard length.isMultiple(of: 18) else { return nil }
                case 4:
                    guard !hasComments,
                          completeFLACComments(data.subdata(in: start..<end)) else { return nil }
                    hasComments = true
                case 6:
                    // Preserve AVFoundation's artwork selection for files
                    // carrying several pictures or nonstandard picture data.
                    guard !hasPicture,
                          parseFLACPicture(data.subdata(in: start..<end)) != nil else { return nil }
                    hasPicture = true
                default: return nil
                }
            }
            cursor = end
            if header & 0x80 != 0 {
                complete = true
                break
            }
        }
        guard complete, let flac = parseFLACMetadata(from: data),
              (flac.duration ?? 0) > 0, (flac.sampleRate ?? 0) > 0,
              let bitDepth = flac.bitDepth, (4...32).contains(bitDepth) else { return nil }
        var metadata = Metadata()
        applyFLACFallback(to: &metadata, parsed: flac)
        metadata.repairAlbumTitle()
        return metadata
    }

    /// MP3 的音频参数不开 AVFoundation: 帧头给采样率与码率, Xing/Info/VBRI 头给总帧数。
    /// ID3v2 必须整段在手(截断的交回原路径, 补读会再扩大范围); v2.2、MPEG Layer I/II、
    /// 自由码率、找不到能互相印证的帧都返回 nil。标签由调用方随后的 ID3 原生解析补上。
    static func completeMP3Metadata(from data: Data, fileExtension: String) -> Metadata? {
        guard fileExtension.lowercased() == "mp3", data.count >= 4 else { return nil }
        var audioStart = 0
        if let tagByteCount = id3TagByteCount(in: data) {
            guard (3...4).contains(Int(data[data.startIndex + 3])), tagByteCount <= data.count else { return nil }
            audioStart = tagByteCount
        }
        guard let stream = MPEGAudioStreamParser.parse(data, audioStart: audioStart) else { return nil }
        var metadata = Metadata()
        metadata.sampleRate = stream.sampleRate
        // AVFoundation 对 MP3 报每声道 0 bit, 保持一致。
        metadata.bitDepth = 0
        metadata.audioCodec = .mp3
        if let duration = stream.exactDuration {
            metadata.duration = duration
            metadata.bitRate = stream.headerAverageBitRateKbps ?? stream.bitRateKbps
        } else {
            // 没有时长头: 和 AVFoundation 只拿到一段前缀时一样, 先按手里的字节估;
            // 远端读取会再用整个文件的大小折算(RemoteMetadataReadPolicy.correctedMP3Duration)。
            let kbps = stream.scannedAverageBitRateKbps ?? Double(stream.bitRateKbps)
            let trailingID3v1 = data.count >= 128
                && data[data.endIndex - 128] == 0x54 && data[data.endIndex - 127] == 0x41
                && data[data.endIndex - 126] == 0x47 ? 128 : 0
            let audioBytes = data.count - stream.frameOffset - trailingID3v1
            guard audioBytes > 0, kbps > 0 else { return nil }
            metadata.duration = Double(audioBytes) / (kbps * 125)
            metadata.bitRate = Int(kbps.rounded())
        }
        return metadata
    }

    /// 完整 `moov` 的 M4A/M4B/ALAC: 时长、编码、采样率、位深、码率与 iTunes 标签都从
    /// 原子里读。明说了 SBR 的 HE-AAC 也在这里读(采样率与 AVFoundation 一样报 AAC 核心的);
    /// 认不准的结构(没明说的低采样率 AAC、多条音轨、QuickTime 键表等)返回 nil 交回 AVFoundation。
    /// 歌词与 ReplayGain、版权、章节数仍由 applyingRangeFallbacks 里的现有解析补齐。
    static func completeISOBaseMediaMetadata(from data: Data, fileExtension: String) -> Metadata? {
        guard isoBaseMediaExtensions.contains(fileExtension.lowercased()),
              let parsed = ISOBaseMediaNativeMetadataParser.parse(data) else { return nil }
        var metadata = Metadata()
        metadata.duration = parsed.duration
        metadata.sampleRate = parsed.sampleRate
        // AAC 每声道 0 bit, ALAC 取配置里的源位深, 都与 AVFoundation 报的一致。
        metadata.bitDepth = parsed.bitDepth ?? 0
        metadata.audioCodec = ContainerAudioCodecPolicy.codec(sampleEntry: parsed.codecFourCC)
        if let bitsPerSecond = parsed.averageBitRate {
            metadata.applyAudioProperties(bitRateKbps: Double(bitsPerSecond / 1_000))
        }
        func text(_ value: String?) -> String? { value.flatMap { decodedText($0) } }
        let titles = parsed.titles.compactMap { text($0) }
        metadata.title = MetadataTitleResolutionPolicy.preferredEmbeddedTitle(
            from: titles.flatMap {
                [EmbeddedTitleCandidate(value: $0, source: .common),
                 EmbeddedTitleCandidate(value: $0, source: .iTunesSongName)]
            }
        )
        var artists: [String] = []
        for artist in parsed.artists.compactMap({ text($0) }) where !artists.contains(where: {
            $0.compare(artist, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }) {
            artists.append(artist)
        }
        metadata.sourceArtistNames = artists.isEmpty ? nil : artists
        if artists.count > 1 {
            metadata.artist = artists.joined(separator: "; ")
        } else {
            metadata.artist = artists.first
        }
        metadata.albumTitle = text(parsed.albumTitle)
        var albumArtists: [String] = []
        for artist in parsed.albumArtists.compactMap({ text($0) }) where !albumArtists.contains(where: {
            $0.compare(artist, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }) {
            albumArtists.append(artist)
        }
        if albumArtists.count > 1 {
            metadata.albumArtist = albumArtists.joined(separator: "; ")
        } else {
            metadata.albumArtist = albumArtists.first ?? text(parsed.albumArtist)
        }
        metadata.trackNumber = parsed.trackNumber
        metadata.discNumber = parsed.discNumber
        metadata.year = parsedYear(text(parsed.releaseDate))
        metadata.genre = text(parsed.userGenre)
            ?? parsed.predefinedGenreCode.flatMap(ID3GenreNames.name(forMP4GenreCode:))
        metadata.coverArtData = parsed.coverArtData
        metadata.lyricsText = text(parsed.lyrics)
        metadata.repairAlbumTitle()
        return metadata
    }

    private static func completeFLACComments(_ block: Data) -> Bool {
        var cursor = 0
        guard let vendorLength = readUInt32LE(block, cursor: &cursor),
              skip(vendorLength, in: block, cursor: &cursor),
              let count = readUInt32LE(block, cursor: &cursor), count <= 10_000 else { return false }
        for _ in 0..<count {
            guard let length = readUInt32LE(block, cursor: &cursor),
                  length <= block.count - cursor,
                  let field = EmbeddedTagMetadataParser.vorbisCommentField(
                    block.subdata(in: cursor..<(cursor + length))
                  ) else { return false }
            let key = field.key.uppercased()
            guard !key.isEmpty,
                  key != "METADATA_BLOCK_PICTURE", key != "COVERART" else { return false }
            cursor += length
        }
        return cursor == block.count
    }

    private static func applyingRangeFallbacks(
        to base: Metadata, data: Data, fileExtension: String, id3TailData: Data?,
        flacAlreadyParsed: Bool = false
    ) -> Metadata {
        var metadata = base
        applyISOBaseMediaLyricsFallback(to: &metadata, data: data, fileExtension: fileExtension)
        applyISOBaseMediaReplayGainFallback(to: &metadata, data: data, fileExtension: fileExtension)
        applyID3Fallback(to: &metadata, data: data, tailData: id3TailData)
        if !flacAlreadyParsed {
            applyFLACFallback(to: &metadata, data: data, fileExtension: fileExtension)
        }
        applyWAVEFallback(to: &metadata, data: data, fileExtension: fileExtension)
        applyMPEGFrameFallback(to: &metadata, data: data, fileExtension: fileExtension)
        applyADTSFrameFallback(to: &metadata, data: data, fileExtension: fileExtension)
        applyContainerTagFallback(to: &metadata, headData: data, tailData: id3TailData,
                                  fileExtension: fileExtension)
        applyStreamHeaderFallback(to: &metadata, data: data, fileExtension: fileExtension)
        applyFLACEffectiveBitDepth(to: &metadata, data: data, fileExtension: fileExtension)
        metadata.repairAlbumTitle()
        return metadata
    }

    /// 编码写在文件头里、AVFoundation 又打不开的容器(CAF 它能打开,这里再核对一遍)。
    /// APE 的头里还有总样本数,远端只读首尾两段时靠它出时长。
    private static let streamHeaderContainers: Set<AudioFormat> = [.wma, .wv, .caf, .mka, .webm, .ape, .dsf]
    private static let streamHeaderReadLimit = 1024 * 1024
    /// 查实际位深时读多少音频帧。24 bit 立体声一帧 4096 样本补零后大约十几 KB,够看几十帧。
    static let flacFrameInspectionByteCount = 1024 * 1024

    /// DSF 文件头给出整首的 DSD 采样参数；其余容器只补读取器缺少的字段。
    private static func applyStreamHeaderFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard let container = AudioFormat.from(fileExtension: fileExtension),
              streamHeaderContainers.contains(container),
              let info = AudioStreamHeaderParser.parse(data, container: container) else { return }
        if container == .dsf {
            metadata.duration = info.duration
            metadata.sampleRate = info.sampleRate
            metadata.bitDepth = info.bitDepth
            return
        }
        if metadata.audioCodec == nil { metadata.audioCodec = info.codec }
        if (metadata.sampleRate ?? 0) <= 0, let rate = info.sampleRate { metadata.sampleRate = rate }
        if (metadata.bitDepth ?? 0) <= 0, let depth = info.bitDepth { metadata.bitDepth = depth }
        if !(metadata.duration?.isFinite == true && (metadata.duration ?? 0) > 0),
           let duration = info.duration {
            metadata.duration = duration
        }
    }

    /// 手里的字节已经越过元数据块、带着音频帧时,顺手查实际位深。
    private static func applyFLACEffectiveBitDepth(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard fileExtension.lowercased() == "flac", metadata.effectiveBitDepth == nil,
              let declared = metadata.bitDepth, declared > 16,
              case .offset(let start) = FLACEffectiveBitDepthParser.audioOffset(in: data),
              start < data.count else { return }
        let end = min(data.count, start + flacFrameInspectionByteCount)
        metadata.effectiveBitDepth = FLACEffectiveBitDepthParser.effectiveBitDepth(
            frames: data.subdata(in: (data.startIndex + start)..<(data.startIndex + end)),
            declaredBitDepth: declared
        )?.effectiveBitDepth
    }

    /// 本地文件:按块头跳过元数据(大封面不用读进来),读一段音频帧。
    static func readFLACEffectiveBitDepth(from url: URL, declaredBitDepth: Int) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let offset = FLACEffectiveBitDepthParser.audioOffset { position in
            guard (try? handle.seek(toOffset: UInt64(position))) != nil,
                  let bytes = try? handle.read(upToCount: 4), bytes.count == 4 else { return nil }
            return [UInt8](bytes)
        }
        guard case .offset(let start) = offset,
              (try? handle.seek(toOffset: UInt64(start))) != nil,
              let frames = try? handle.read(upToCount: flacFrameInspectionByteCount),
              !frames.isEmpty else { return nil }
        return FLACEffectiveBitDepthParser.effectiveBitDepth(
            frames: frames,
            declaredBitDepth: declaredBitDepth
        )?.effectiveBitDepth
    }

    /// Parses a complete fast-start or trailing `moov` without pretending
    /// arbitrary head/tail bytes are adjacent in the original file. The slice
    /// builder retains only `ftyp` + `moov`, which is a valid metadata-only
    /// container and therefore preserves AVFoundation's tag handling.
    static func readISOBaseMediaMetadata(
        head: Data,
        tail: Data,
        fileExtension: String
    ) async -> Metadata? {
        guard isoBaseMediaExtensions.contains(fileExtension.lowercased()),
              let metadataFile = ISOBaseMediaMetadataSliceBuilder.makeMetadataFile(
                head: head,
                tail: tail
              ) else {
            return nil
        }
        return await read(from: metadataFile, fileExtension: fileExtension)
    }

    private static func read(from asset: AVAsset) async -> Metadata {
        var metadata = Metadata()

        // Get duration
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds >= 0 {
                metadata.duration = seconds
            }
        }

        // Read common and format-specific metadata. Some Apple-produced M4A
        // files expose their title only in the iTunes or QuickTime key space,
        // where `commonKey` is nil.
        let items = await metadataItems(from: asset)
        if !items.isEmpty {
            var titleCandidates: [EmbeddedTitleCandidate] = []
            var commonArtists: [String] = []
            for item in items {
                guard let key = item.commonKey?.rawValue else { continue }
                let value = try? await item.load(.value)

                switch key {
                case AVMetadataKey.commonKeyTitle.rawValue:
                    if let title = decodedText(value) {
                        titleCandidates.append(.init(value: title, source: .common))
                    }
                case AVMetadataKey.commonKeyArtist.rawValue:
                    if let artist = decodedText(value),
                       !commonArtists.contains(where: {
                           $0.compare(
                            artist,
                            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
                           ) == .orderedSame
                       }) {
                        commonArtists.append(artist)
                    }
                case AVMetadataKey.commonKeyAlbumName.rawValue:
                    metadata.albumTitle = decodedText(value)
                case AVMetadataKey.commonKeyArtwork.rawValue:
                    if let data = value as? Data {
                        metadata.coverArtData = data
                    }
                default:
                    break
                }
            }
            metadata.sourceArtistNames = commonArtists.isEmpty ? nil : commonArtists
            if commonArtists.count > 1 {
                metadata.artist = commonArtists.joined(separator: "; ")
            } else if let artist = commonArtists.first {
                metadata.artist = artist
            }

            // Try format-specific metadata for more detail
            var avLyrics = ID3NativeMetadata()
            // MP4 `gnre` 只是 ID3v1 编号，`©gen` 写了文字时以文字为准。
            var predefinedGenre: String?
            for (index, item) in items.enumerated() {
                guard let identifier = item.identifier else { continue }
                let value = try? await item.load(.value)

                switch identifier {
                case .iTunesMetadataContentRating:
                    let advisory: Int?
                    if let number = value as? NSNumber {
                        advisory = number.intValue
                    } else if let bytes = value as? Data, (1...4).contains(bytes.count) {
                        advisory = bytes.reduce(0) { ($0 << 8) | Int($1) }
                    } else {
                        advisory = decodedText(value).flatMap(Int.init)
                    }
                    if let advisory {
                        var content = metadata.contentMetadata ?? SongContentMetadata()
                        content.iTunesAdvisory = advisory
                        metadata.contentMetadata = content
                    }
                case .iTunesMetadataCopyright, .commonIdentifierCopyrights,
                     .quickTimeMetadataCopyright, .quickTimeUserDataCopyright, .id3MetadataCopyright:
                    if let text = decodedText(value), !text.isEmpty {
                        var content = metadata.contentMetadata ?? SongContentMetadata()
                        content.copyright = content.copyright ?? text
                        metadata.contentMetadata = content
                    }
                case .iTunesMetadataSongName:
                    if let title = decodedText(value) {
                        titleCandidates.append(.init(value: title, source: .iTunesSongName))
                    }
                case .quickTimeMetadataTitle:
                    if let title = decodedText(value) {
                        titleCandidates.append(.init(value: title, source: .quickTimeMetadataTitle))
                    }
                case .quickTimeMetadataDisplayName:
                    if let title = decodedText(value) {
                        titleCandidates.append(.init(value: title, source: .quickTimeMetadataDisplayName))
                    }
                case .quickTimeUserDataFullName:
                    if let title = decodedText(value) {
                        titleCandidates.append(.init(value: title, source: .quickTimeUserDataFullName))
                    }
                case .quickTimeUserDataTrackName:
                    if let title = decodedText(value) {
                        titleCandidates.append(.init(value: title, source: .quickTimeUserDataTrackName))
                    }
                case .iTunesMetadataArtist,
                     .quickTimeMetadataArtist,
                     .quickTimeMetadataAuthor,
                     .quickTimeUserDataArtist,
                     .quickTimeUserDataAuthor:
                    metadata.artist = metadata.artist ?? decodedText(value)
                case .iTunesMetadataAlbum,
                     .quickTimeMetadataAlbum,
                     .quickTimeUserDataAlbum:
                    metadata.albumTitle = metadata.albumTitle ?? decodedText(value)
                case .iTunesMetadataAlbumArtist, .id3MetadataBand:
                    metadata.albumArtist = metadata.albumArtist ?? decodedText(value)
                case .iTunesMetadataCoverArt, .quickTimeMetadataArtwork:
                    if metadata.coverArtData == nil, let data = value as? Data {
                        metadata.coverArtData = data
                    }
                case .iTunesMetadataTrackNumber:
                    // `trkn` comes back as its binary payload, not text.
                    if let data = value as? Data {
                        if let pair = MP4IndexPairAtom.decode(data) {
                            metadata.trackNumber = pair.number
                        }
                    } else if let num = value as? Int {
                        metadata.trackNumber = num
                    } else if let str = decodedText(value) {
                        metadata.trackNumber = Int(str.split(separator: "/").first.map(String.init) ?? "")
                    }
                case .id3MetadataTrackNumber:
                    if let str = decodedText(value) {
                        metadata.trackNumber = Int(str.split(separator: "/").first.map(String.init) ?? "")
                    } else if let num = value as? Int {
                        metadata.trackNumber = num
                    }
                case .id3MetadataPartOfASet:
                    if let str = decodedText(value) {
                        metadata.discNumber = Int(str.split(separator: "/").first.map(String.init) ?? "")
                    }
                case .iTunesMetadataDiscNumber:
                    // `disk` has the same binary layout as `trkn`.
                    if let data = value as? Data {
                        if let pair = MP4IndexPairAtom.decode(data) {
                            metadata.discNumber = pair.number
                        }
                    } else if let num = value as? Int {
                        metadata.discNumber = num
                    } else if let str = decodedText(value) {
                        metadata.discNumber = Int(str.split(separator: "/").first.map(String.init) ?? "")
                    }
                case .id3MetadataYear, .id3MetadataRecordingTime:
                    if let str = decodedText(value) {
                        metadata.year = Int(String(str.prefix(4)))
                    }
                case .iTunesMetadataReleaseDate,
                     .quickTimeMetadataYear,
                     .quickTimeUserDataCreationDate:
                    metadata.year = metadata.year ?? parsedYear(decodedText(value))
                case .id3MetadataContentType:
                    // TCON 原样交出来：ID3v2.3 的 `(17)` 编号、ID3v2.4 的 NUL 多值都要换成流派名。
                    metadata.genre = ID3GenreNames.normalizedTCON(decodedText(value))
                case .iTunesMetadataPredefinedGenre:
                    let code: Int?
                    if let number = value as? NSNumber {
                        code = number.intValue
                    } else if let bytes = value as? Data, (1...2).contains(bytes.count) {
                        code = bytes.reduce(0) { ($0 << 8) | Int($1) }
                    } else {
                        code = decodedText(value).flatMap { Int($0) }
                    }
                    predefinedGenre = predefinedGenre ?? code.flatMap(ID3GenreNames.name(forMP4GenreCode:))
                case .iTunesMetadataUserGenre,
                     .quickTimeMetadataGenre,
                     .quickTimeUserDataGenre:
                    metadata.genre = metadata.genre ?? decodedText(value)
                case .id3MetadataUnsynchronizedLyric, .iTunesMetadataLyrics:
                    if let text = decodedText(value), !text.isEmpty {
                        let language = item.extendedLanguageTag
                            .flatMap { LyricLanguageCodePolicy.canonicalIdentifier($0) }
                        let attributes = try? await item.load(.extraAttributes)
                        let descriptor = attributes?[.info] as? String ?? ""
                        let frame = ID3LyricsFrame(text: text, languageCode: language, description: descriptor)
                        avLyrics.collect(frame, afterPrimaryFrames: false, at: index,
                                         fieldName: identifier == .iTunesMetadataLyrics ? "©lyr" : "USLT")
                    }
                case .id3MetadataSynchronizedLyric:
                    if let data = try? await item.load(.dataValue),
                       let frame = parseID3SynchronizedLyricsFrame(data) {
                        avLyrics.collect(frame, afterPrimaryFrames: true, at: index)
                    }
                case .id3MetadataUserText:
                    // TXXX frames: ReplayGain tags stored in extraAttributes[.info]
                    if let extras = try? await item.load(.extraAttributes),
                       let desc = extras[.info] as? String {
                        let stringValue = try? await item.load(.stringValue)
                        switch desc.lowercased() {
                        case "replaygain_track_gain":
                            metadata.replayGainTrackGain = parseReplayGainDB(stringValue)
                        case "replaygain_track_peak":
                            metadata.replayGainTrackPeak = Double(stringValue ?? "")
                        case "replaygain_album_gain":
                            metadata.replayGainAlbumGain = parseReplayGainDB(stringValue)
                        case "replaygain_album_peak":
                            metadata.replayGainAlbumPeak = Double(stringValue ?? "")
                        default:
                            if let stringValue {
                                avLyrics.collectUserText((desc, stringValue), at: index)
                            }
                        }
                    }
                default:
                    guard let text = value as? String, !text.isEmpty else { continue }
                    let name = item.key as? String ?? identifier.rawValue.components(separatedBy: "/").last ?? ""
                    let field: EmbeddedLyricField?
                    if identifier == .id3MetadataComments {
                        let descriptor = (try? await item.load(.extraAttributes))?[.info] as? String ?? ""
                        field = ID3EmbeddedLyrics.userField(name: descriptor, text: text).map {
                            EmbeddedLyricField(name: "COMM", text: $0.text,
                                languageCode: $0.languageCode ?? item.extendedLanguageTag.flatMap(LyricLanguageCodePolicy.canonicalIdentifier),
                                role: $0.role)
                        }
                    } else {
                        field = EmbeddedTagMetadataParser.metadata(fromOrderedTagValues: [(name, text)]).lyricFields.first
                    }
                    if let field { avLyrics.collect(field, afterPrimaryFrames: true, at: index) }
                }
            }
            metadata.genre = metadata.genre ?? predefinedGenre
            metadata.title = MetadataTitleResolutionPolicy.preferredEmbeddedTitle(
                from: titleCandidates
            )
            avLyrics.resolveLyrics()
            metadata.mergeLyricFields(avLyrics.fields)
            metadata.lyricsVariants = avLyrics.lyricsVariants
            metadata.lyricsText = avLyrics.lyricsText
            metadata.lyricsLanguageCode = avLyrics.lyricsLanguageCode
            metadata.translatedLyricsText = avLyrics.translatedLyricsText
            metadata.translatedLyricsLanguageCode = avLyrics.translatedLyricsLanguageCode
            metadata.languageTaggedLyrics = avLyrics.languageTaggedLyrics
            metadata.languageTaggedTranslations = avLyrics.languageTaggedTranslations
        }

        // Get audio format details
        if let tracks = try? await asset.load(.tracks) {
            for track in tracks {
                if track.mediaType == .audio {
                    if let formatDescriptions = try? await track.load(.formatDescriptions) {
                        for desc in formatDescriptions {
                            let basicDescription = CMAudioFormatDescriptionGetStreamBasicDescription(desc)
                            if let basic = basicDescription?.pointee {
                                metadata.applyAudioProperties(sampleRate: basic.mSampleRate)
                                metadata.bitDepth = Int(basic.mBitsPerChannel)
                                if let codec = ContainerAudioCodecPolicy.codec(
                                    coreAudioFormatID: basic.mFormatID
                                ) {
                                    metadata.audioCodec = codec
                                }
                                // ALAC 的每声道位数报 0，源位深写在格式标志里。
                                if basic.mFormatID == kAudioFormatAppleLossless,
                                   let depth = AppleMusicLocalFileDetailsPolicy.bitDepth(
                                       codecID: basic.mFormatID,
                                       bitsPerChannel: basic.mBitsPerChannel,
                                       formatFlags: basic.mFormatFlags
                                   ) {
                                    metadata.bitDepth = depth
                                }
                            }
                        }
                    }

                    if let bitRate = try? await track.load(.estimatedDataRate) {
                        metadata.applyAudioProperties(bitRateKbps: Double(bitRate / 1000))
                    }
                }
            }
        }

        metadata.repairAlbumTitle()
        return metadata
    }

    private static func metadataItems(from asset: AVAsset) async -> [AVMetadataItem] {
        var items: [AVMetadataItem] = []
        var projected = Set<String>()
        func addProjection(_ projection: [AVMetadataItem]) {
            // AVAsset.metadata can repeat all frames already exposed by its format-specific projection.
            // Take repeated values together from the same projection.
            items += projection.filter { item in
                guard let key = item.identifier?.rawValue else { return true }
                return !projected.contains(key)
            }
            projected.formUnion(projection.compactMap { $0.identifier?.rawValue })
        }
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for format in formats {
                if let values = try? await asset.loadMetadata(for: format) { addProjection(values) }
            }
        }
        if let values = try? await asset.load(.metadata) { addProjection(values) }
        if let common = try? await asset.load(.commonMetadata) { addProjection(common) }
        return items
    }

    private static let id3MetadataReadLimit = ISOBaseMediaRangeReader.maximumMetadataByteCount
    private static let waveHeaderReadLimit = 1024 * 1024
    private static let mpegHeaderReadLimit = 512 * 1024
    private static let isoBaseMediaExtensions: Set<String> = [
        "m4a", "m4b", "m4r", "mp4", "m4v", "mov", "alac",
    ]
    private static let boundedContainerTagExtensions: Set<String> = [
        "ogg", "oga", "opus", "speex", "spx", "ape", "wv", "mpc", "mpp",
        "tta", "tak", "wma", "asf",
        "mod", "xm", "it", "s3m", "stm", "mtm", "ptm",
    ]
    private static let apeTailTagExtensions: Set<String> = [
        "ape", "wv", "mpc", "mpp", "tta", "tak",
    ]
    private static let id3ContainerTagExtensions: Set<String> = [
        "dff", "aiff", "aif", "aifc", "wav", "wave", "bwf",
    ]
    private static let genericEOFTagExtensions: Set<String> = [
        "aac", "dts", "dtshd", "dts-hd", "dtswav", "ac3", "eac3", "ec3",
        "mlp", "truehd", "thd", "amr", "awb", "atrac", "oma", "aa3",
        "at3", "shn", "qoa", "au", "snd", "caf",
    ]

    private static func applyISOBaseMediaLyricsFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard isoBaseMediaExtensions.contains(fileExtension.lowercased()),
              let payload = ISOBaseMediaLyricsParser.payload(in: data) else {
            return
        }
        metadata.mergeLyricFields(payload.fields)
        if let lyrics = payload.lyrics {
            metadata.lyricsText = lyrics
            metadata.lyricsLanguageCode = payload.lyricsLanguageCode
            metadata.lyricsVariants = payload.lyricsVariants
        }
        if let translatedLyrics = payload.translatedLyrics {
            metadata.translatedLyricsText = translatedLyrics
            metadata.translatedLyricsLanguageCode = payload.translatedLyricsLanguageCode
        }
        metadata.languageTaggedLyrics.merge(payload.languageTaggedLyrics) { current, _ in current }
        metadata.languageTaggedTranslations.merge(payload.languageTaggedTranslations) {
            current, _ in current
        }
    }

    /// M4A files keep ReplayGain in iTunes freeform items; the AVFoundation
    /// pass above only reads the ID3 form.
    private static func applyISOBaseMediaReplayGainFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard isoBaseMediaExtensions.contains(fileExtension.lowercased()) else { return }
        if let content = ISOBaseMediaLyricsParser.contentMetadata(in: data) {
            var inspected = content.fillingMissing(from: metadata.contentMetadata)
            inspected.artistCredits = EmbeddedTagMetadataParser.parse(head: data, fileExtension: fileExtension)?.artistCredits ?? []
            metadata.contentMetadata = inspected
        }
        guard let tags = ISOBaseMediaLyricsParser.replayGainTags(in: data) else {
            return
        }
        metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? tags.trackGain
        metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? tags.trackPeak
        metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? tags.albumGain
        metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? tags.albumPeak
    }

    private static func readISOBaseMediaMetadataFile(
        from url: URL,
        fileExtension: String
    ) -> Data? {
        guard isoBaseMediaExtensions.contains(fileExtension.lowercased()),
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }
        let rangeSizes = RemoteMetadataReadPolicy.containerTailReadSizes(
            fileSize: Int64(clamping: fileSize)
        )
        for byteCount in rangeSizes {
            try? handle.seek(toOffset: 0)
            guard let head = try? handle.read(upToCount: byteCount), !head.isEmpty else {
                continue
            }
            if let metadataFile = ISOBaseMediaMetadataSliceBuilder.makeMetadataFile(
                head: head,
                tail: Data()
            ) {
                return metadataFile
            }

            guard UInt64(byteCount) < fileSize else { continue }
            try? handle.seek(toOffset: fileSize - UInt64(byteCount))
            guard let tail = try? handle.read(upToCount: byteCount) else { continue }
            if let metadataFile = ISOBaseMediaMetadataSliceBuilder.makeMetadataFile(
                head: head,
                tail: tail
            ) {
                return metadataFile
            }
        }
        return nil
    }

    private static func applyWAVEFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard ["wav", "wave"].contains(fileExtension.lowercased()),
              let info = WAVEHeaderParser.parse(data) else {
            return
        }

        // AVFoundation bases the duration on the bytes physically present in
        // a truncated Range temp file (about 0.5 s for a 256 KB PCM prefix).
        // RIFF's data-chunk byte count describes the complete remote payload,
        // so it is authoritative for both full local files and partial reads.
        metadata.duration = info.duration
        metadata.sampleRate = info.sampleRate
        metadata.bitRate = info.bitRateKbps
        metadata.bitDepth = info.bitDepth
    }

    /// SFBAudioEngine already powers the complete-file decoder and supports
    /// the metadata families AVFoundation commonly skips (APEv2, Vorbis
    /// comments, ASF, DSF/DFF ID3, and several legacy lossless containers).
    /// Use it as a local-file fallback while preserving AVFoundation/native
    /// values that were decoded successfully.
    private static func applySFBAudioFallback(to metadata: inout Metadata, url: URL, fileExtension: String) {
        let needsCoverArt = metadata.coverArtData == nil
        let parsed: Metadata? = autoreleasepool {
            guard let audioFile = try? AudioFile(readingPropertiesAndMetadataFrom: url) else {
                return nil
            }
            let tags = audioFile.metadata
            let properties = audioFile.properties
            let coverArtData: Data?
            if needsCoverArt {
                let rawCover = tags.attachedPictures(ofType: .frontCover).first?.imageData
                    ?? tags.attachedPictures.first?.imageData
                coverArtData = rawCover.map { Data($0) }
            } else {
                coverArtData = nil
            }

            var fallback = Metadata(
                title: tags.title,
                artist: tags.artist,
                albumTitle: tags.albumTitle,
                albumArtist: tags.albumArtist,
                trackNumber: tags.trackNumber,
                discNumber: tags.discNumber,
                year: parsedYear(tags.releaseDate),
                genre: tags.genre,
                duration: properties.duration,
                coverArtData: coverArtData,
                bitDepth: properties.bitDepth,
                replayGainTrackGain: tags.replayGainTrackGain,
                replayGainTrackPeak: tags.replayGainTrackPeak,
                replayGainAlbumGain: tags.replayGainAlbumGain,
                replayGainAlbumPeak: tags.replayGainAlbumPeak,
                lyricsText: tags.lyrics
            )
            if let additional = tags.additionalMetadata {
                var values: [String: [String]] = [:]
                for (key, item) in additional {
                    guard let name = key as? String else { continue }
                    if let strings = item as? [String] { values[name] = strings }
                    else if let string = item as? String { values[name] = [string] }
                }
                var fields: [EmbeddedLyricField]
                if ["mp3", "mp2", "mp1"].contains(fileExtension) {
                    fields = values.keys.sorted().flatMap { name in
                        (values[name] ?? []).compactMap { ID3EmbeddedLyrics.userField(name: name, text: $0) }
                    }
                } else {
                    fields = EmbeddedTagMetadataParser.metadata(fromTagValues: values).lyricFields
                }
                // TagLib can uppercase the original keys. Keep the spelling and language from the file.
                for index in fields.indices {
                    let field = fields[index]
                    if let native = metadata.embeddedLyricFields.first(where: {
                        $0.name.caseInsensitiveCompare(field.name) == .orderedSame && $0.role == field.role && $0.text == field.text
                            && (field.languageCode == nil || $0.languageCode == field.languageCode)
                    }) { fields[index] = native }
                }
                fallback.includeLyricTracks(fields)
            }
            fallback.applyAudioProperties(
                sampleRate: properties.sampleRate,
                bitRateKbps: properties.bitrate
            )
            return fallback
        }
        guard var fallback = parsed else { return }
        // TagLib can expose the first USLT as generic lyrics even when its descriptor marks it as a translation.
        if let lyrics = fallback.lyricsText, lyrics != metadata.lyricsText,
           lyrics == metadata.translatedLyricsText || metadata.languageTaggedTranslations.values.contains(lyrics)
            || metadata.embeddedLyricFields.contains(where: { $0.role != .original && $0.text == lyrics }) {
            fallback.lyricsText = nil
            fallback.lyricsVariants.removeAll { $0.text == lyrics }
        }
        // The dictionary adds fields but cannot recover their physical order.
        metadata.fillMissing(from: fallback, preferringIncomingLyricOrder: false)
    }

    /// TagLib's module properties carry no length. DUMB works one out by
    /// running through the pattern order when it opens the module (modules
    /// are small, and nothing is rendered), so the decoder is the source.
    private static func applyTrackerModuleDuration(to metadata: inout Metadata, url: URL) {
        guard AudioFormat.from(fileExtension: url.pathExtension)?.isTrackerModule == true,
              !(metadata.duration?.isFinite == true && (metadata.duration ?? 0) > 0),
              // Named explicitly: SFB's content sniffing misroutes `.s3m`/`.it`.
              let decoder = try? SFBAudioEngine.AudioDecoder(url: url, decoderName: .module),
              (try? decoder.open()) != nil else { return }
        defer { try? decoder.close() }
        let sampleRate = decoder.processingFormat.sampleRate
        let frames = decoder.length
        guard sampleRate > 0, frames > 0 else { return }
        metadata.duration = Double(frames) / sampleRate
    }

    /// Containers whose tags only FFmpeg's demuxer reads here: TagLib in this
    /// SFB build has no Matroska, RealMedia, Wave64 or RF64 support. MPEG
    /// Layer I/II is included for its technical properties.
    private static let ffmpegContainerTagExtensions: Set<String> = [
        "mka", "webm", "weba", "ra", "w64", "rf64", "bw64", "mp2", "mpa", "mp1", "m2a",
    ]

    private static func applyFFmpegContainerFallback(
        to metadata: inout Metadata,
        url: URL,
        fileExtension: String
    ) async {
        // The Apple TV target shares this reader but not the bounded FFmpeg
        // worker, so there these containers keep file-name titles.
        #if !os(tvOS)
        guard ffmpegContainerTagExtensions.contains(fileExtension)
                || ffmpegContainerTagExtensions.contains(url.pathExtension.lowercased()),
              let container = try? await FFmpegAudioDecoder().containerMetadata(for: url)
        else { return }
        if let parsed = EmbeddedTagMetadataParser.parseContainerTags(
            container.tags,
            coverArtData: container.coverArtData
        ) {
            apply(parsed, to: &metadata, preferringIncomingLyricOrder: false)
        }
        var technical = Metadata()
        if container.info.duration.isFinite, container.info.duration > 0 {
            technical.duration = container.info.duration
        }
        technical.bitDepth = container.info.bitDepth
        technical.applyAudioProperties(
            sampleRate: container.info.sampleRate,
            bitRateKbps: container.info.bitRate.map(Double.init)
        )
        metadata.fillMissing(from: technical)
        #endif
    }

    /// Applies dependency-free parsers to bounded remote ranges. ID3 carried
    /// inside DSF/DFF, AIFF, or RIFF is extracted first and then handed to the
    /// same text/artwork parser used by MP3.
    private static func applyContainerTagFallback(
        to metadata: inout Metadata,
        headData: Data,
        tailData: Data?,
        fileExtension: String
    ) {
        let parsed = EmbeddedTagMetadataParser.parse(
            head: headData,
            tail: tailData,
            fileExtension: fileExtension
        )
        if let parsed {
            apply(parsed, to: &metadata)
        }
        if let id3 = EmbeddedTagMetadataParser.embeddedID3Data(
            head: headData,
            tail: tailData,
            fileExtension: fileExtension
        ) {
            if parsed != nil, ["wav", "wave"].contains(fileExtension.lowercased()) {
                // RIFF INFO has no reliable text encoding. Prefer the explicitly
                // encoded ID3 fields when the file carries both sets of tags.
                var tagged = Metadata(duration: metadata.duration)
                applyID3Fallback(to: &tagged, data: id3)
                if tagged.artist != nil { metadata.sourceArtistNames = nil }
                tagged.fillMissing(from: metadata)
                metadata = tagged
            } else {
                applyID3Fallback(to: &metadata, data: id3)
            }
        }
    }

    private static func apply(_ parsed: EmbeddedTagMetadata, to metadata: inout Metadata, preferringIncomingLyricOrder: Bool = true) {
        metadata.contentMetadata = SongContentMetadata.filling(
            releaseType: parsed.releaseType, albumVersion: parsed.albumVersion, artistCredits: parsed.artistCredits.isEmpty ? nil : parsed.artistCredits, into: metadata.contentMetadata
        )
        metadata.title = preferredMetadataText(current: metadata.title, rawID3: parsed.title)
        if let artists = parsed.artists, !artists.isEmpty {
            metadata.sourceArtistNames = artists
            metadata.artist = artists.count > 1
                ? artists.joined(separator: "; ")
                : preferredMetadataText(current: metadata.artist, rawID3: artists.first)
        } else {
            metadata.artist = preferredMetadataText(current: metadata.artist, rawID3: parsed.artist)
        }
        metadata.albumTitle = preferredMetadataText(
            current: metadata.albumTitle,
            rawID3: parsed.albumTitle
        )
        metadata.albumArtist = preferredMetadataText(
            current: metadata.albumArtist,
            rawID3: parsed.albumArtist
        )
        metadata.trackNumber = metadata.trackNumber ?? parsed.trackNumber
        metadata.discNumber = metadata.discNumber ?? parsed.discNumber
        metadata.year = metadata.year ?? parsed.year
        metadata.genre = GenreTagValues.names(in: parsed.genre).count > 1
            ? parsed.genre
            : preferredMetadataText(current: metadata.genre, rawID3: parsed.genre)
        metadata.mergeLyricFields(parsed.lyricFields)
        metadata.mergeEmbeddedLyrics(
            parsed.lyrics,
            languageCode: parsed.lyricsLanguageCode,
            variants: parsed.lyricsVariants, preferringIncomingOrder: preferringIncomingLyricOrder
        )
        if metadata.translatedLyricsText == nil {
            metadata.translatedLyricsText = parsed.translatedLyrics
            metadata.translatedLyricsLanguageCode = parsed.translatedLyricsLanguageCode
        } else if metadata.translatedLyricsText == parsed.translatedLyrics,
                  metadata.translatedLyricsLanguageCode == nil {
            metadata.translatedLyricsLanguageCode = parsed.translatedLyricsLanguageCode
        }
        metadata.languageTaggedLyrics.merge(parsed.languageTaggedLyrics) { current, _ in current }
        metadata.languageTaggedTranslations.merge(parsed.languageTaggedTranslations) {
            current, _ in current
        }
        metadata.coverArtData = metadata.coverArtData ?? parsed.coverArtData
        metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? parsed.replayGainTrackGain
        metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? parsed.replayGainTrackPeak
        metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? parsed.replayGainAlbumGain
        metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? parsed.replayGainAlbumPeak
    }

    private static func parsedYear(_ value: String?) -> Int? {
        guard let value else { return nil }
        let digits = value.filter(\.isNumber)
        guard digits.count >= 4 else { return nil }
        return Int(digits.prefix(4))
    }

    private static func applyID3Fallback(
        to metadata: inout Metadata,
        data tagData: Data,
        tailData: Data? = nil
    ) {
        applyID3ChapterCount(to: &metadata, tagData: tagData)
        let text = ID3TextMetadataParser.parse(head: tagData, tail: tailData)
        let artwork = parseID3Metadata(from: tagData)
        guard text != nil || artwork != nil else { return }

        // AVFoundation may reject a truncated cloud-Range temp file even
        // though its complete ID3v2 tag is present at byte zero. Keep its
        // values when available, but fill every missing field from the small
        // native parser below. Previously this fallback only recovered APIC,
        // so a readable TIT2 still fell back to the filename.
        metadata.title = preferredMetadataText(current: metadata.title, rawID3: text?.title)
        if let artists = text?.artists {
            metadata.sourceArtistNames = artists
            if artists.count > 1 {
                metadata.artist = artists.joined(separator: "; ")
            } else {
                metadata.artist = preferredMetadataText(
                    current: metadata.artist,
                    rawID3: artists.first
                )
            }
        } else {
            metadata.artist = preferredMetadataText(current: metadata.artist, rawID3: text?.artist)
        }
        metadata.albumTitle = preferredMetadataText(current: metadata.albumTitle, rawID3: text?.albumTitle)
        if let albumArtists = text?.albumArtists, albumArtists.count > 1 {
            metadata.albumArtist = albumArtists.joined(separator: "; ")
        } else {
            metadata.albumArtist = preferredMetadataText(current: metadata.albumArtist, rawID3: text?.albumArtist)
        }
        metadata.trackNumber = metadata.trackNumber ?? text?.trackNumber
        metadata.discNumber = metadata.discNumber ?? text?.discNumber
        metadata.year = metadata.year ?? text?.year
        // AVFoundation 读 TCON 只交出一个值时，原生解析拿到的几个流派为准（同 FLAC 的处理）。
        metadata.genre = GenreTagValues.names(in: text?.genre).count > GenreTagValues.names(in: metadata.genre).count
            ? text?.genre
            : (metadata.genre ?? text?.genre)
        metadata.contentMetadata = SongContentMetadata.filling(
            releaseType: text?.releaseType, albumVersion: text?.albumVersion, artistCredits: text?.artistCredits.isEmpty == false ? text?.artistCredits : nil, into: metadata.contentMetadata
        )
        if let copyright = text?.copyright {
            var content = metadata.contentMetadata ?? SongContentMetadata()
            content.copyright = content.copyright ?? copyright
            metadata.contentMetadata = content
        }
        metadata.coverArtData = metadata.coverArtData ?? artwork?.coverArtData
        metadata.mergeEmbeddedLyrics(
            artwork?.lyricsText,
            languageCode: artwork?.lyricsLanguageCode,
            variants: artwork?.lyricsVariants ?? []
        )
        if metadata.translatedLyricsText == nil {
            metadata.translatedLyricsText = artwork?.translatedLyricsText
            metadata.translatedLyricsLanguageCode = artwork?.translatedLyricsLanguageCode
        } else if metadata.translatedLyricsText == artwork?.translatedLyricsText,
                  metadata.translatedLyricsLanguageCode == nil {
            metadata.translatedLyricsLanguageCode = artwork?.translatedLyricsLanguageCode
        }
        if let artwork {
            metadata.mergeLyricFields(artwork.fields)
            metadata.languageTaggedLyrics.merge(artwork.languageTaggedLyrics) { current, _ in
                current
            }
            metadata.languageTaggedTranslations.merge(
                artwork.languageTaggedTranslations
            ) { current, _ in current }
        }
        metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? artwork?.replayGainTrackGain
        metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? artwork?.replayGainTrackPeak
        metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? artwork?.replayGainAlbumGain
        metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? artwork?.replayGainAlbumPeak
    }

    /// 长 MP3 有声书的 CHAP 章节数,资料库按它算章数。只看够长的文件(短的是歌,不为它复制整段标签),
    /// 标签要整段在手才数;少于两章不记,不为一个「1」给每首歌多存一份内容信息。
    private static func applyID3ChapterCount(to metadata: inout Metadata, tagData: Data) {
        guard let duration = metadata.duration, duration.isFinite,
              duration >= SongContentMetadata.chapterLookupMinimumDuration,
              let count = ID3ChapterParser.chapterCount(inCompleteTag: tagData), count > 1 else { return }
        var content = metadata.contentMetadata ?? SongContentMetadata()
        content.embeddedChapterCount = content.embeddedChapterCount ?? count
        metadata.contentMetadata = content
    }

    private static func preferredMetadataText(current: String?, rawID3: String?) -> String? {
        MediaMetadataTextRepair.preferredTagValue(current: current, raw: rawID3)
    }

    private static func applyMPEGFrameFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard fileExtension.lowercased() == "mp3" else { return }
        guard let info = MPEGFrameHeaderParser.parse(data) else { return }
        if (metadata.sampleRate ?? 0) <= 0 {
            metadata.sampleRate = info.sampleRate
        }
        if (metadata.bitRate ?? 0) <= 0 {
            metadata.bitRate = info.bitRateKbps
        }
    }

    /// 裸 ADTS AAC 没有总帧数, 系统解析和 SFB 都按码率估时长(12.03 秒的文件报成 12.42 秒)。
    /// 本地完整文件逐帧数, 只读帧头, 一次一块。ADIF、认不出帧的交回原来的值。
    private static func applyADTSFileDuration(
        to metadata: inout Metadata,
        url: URL,
        fileExtension: String
    ) {
        guard fileExtension.lowercased() == "aac",
              let info = ADTSStreamParser.parseFile(at: url) else { return }
        applyADTS(info, to: &metadata)
    }

    /// 有界读取手里的那一段: 先按其中的完整帧给时长。整个文件都在手里时就是准确值;
    /// 只有开头一段时和系统解析一样偏短, 远端读取随后按文件大小折算
    /// (`ADTSStreamParser.duration(head:tail:fileSize:)`)。
    private static func applyADTSFrameFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard fileExtension.lowercased() == "aac",
              let info = ADTSStreamParser.parse(data) else { return }
        applyADTS(info, to: &metadata)
    }

    private static func applyADTS(_ info: ADTSStreamInfo, to metadata: inout Metadata) {
        guard info.duration.isFinite, info.duration > 0 else { return }
        metadata.duration = info.duration
        // 采样率照 ADTS 头报 AAC 核心的那一档; 系统解析已经给了就不动。
        if (metadata.sampleRate ?? 0) <= 0 { metadata.sampleRate = info.sampleRate }
        if (metadata.bitRate ?? 0) <= 0, let kbps = info.averageBitRateKbps?.finiteInt(), kbps > 0 {
            metadata.bitRate = kbps
        }
    }

    static func id3TagByteCount(in data: Data) -> Int? {
        guard data.count >= 10,
              data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 else {
            return nil
        }
        let tagSize = readSyncSafeInt(data, at: 6)
        let hasFooter = (data[5] & 0x10) != 0
        return 10 + tagSize + (hasFooter ? 10 : 0)
    }

    static func signature(from url: URL) -> AudioFileSignatureKind {
        AudioFileSignaturePolicy.inspect(
            readPrefix(from: url, byteCount: 64 * 1024)
        )
    }

    private static func readID3FallbackData(from url: URL) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }

        var result = Data()
        if let header = try? handle.read(upToCount: 10),
           let tagByteCount = id3TagByteCount(in: header) {
            // Two MPEG audio headers after the tag supply the clock for frame-count SYLT.
            let cappedByteCount = min(tagByteCount + 8 * 1024, id3MetadataReadLimit)
            try? handle.seek(toOffset: 0)
            result = (try? handle.read(upToCount: cappedByteCount)) ?? Data()
        }

        if let fileSize = try? handle.seekToEnd(), fileSize >= 128 {
            try? handle.seek(toOffset: fileSize - 128)
            if let tail = try? handle.read(upToCount: 128), tail.count == 128 {
                result.append(tail)
            }
        }
        return result
    }

    private struct ID3NativeMetadata {
        var coverArtData: Data?
        var lyricsText: String?
        var lyricsLanguageCode: String?
        var translatedLyricsText: String?
        var translatedLyricsLanguageCode: String?
        var languageTaggedLyrics: [String: String] = [:]
        var languageTaggedTranslations: [String: String] = [:]
        /// 同一首歌原文的几帧按文件顺序保留。
        var lyricsVariants: [EmbeddedLyricsVariant] = []
        var replayGainTrackGain: Double?
        var replayGainTrackPeak: Double?
        var replayGainAlbumGain: Double?
        var replayGainAlbumPeak: Double?

        var fields: [EmbeddedLyricField] = []
        private var alternateFrames: [EmbeddedLyricField] = []
        private var firstOffset: [String: Int] = [:]

        mutating func collect(_ frame: ID3LyricsFrame, afterPrimaryFrames: Bool, at offset: Int, fieldName: String? = nil) {
            let field = ID3EmbeddedLyrics.declaredField(name: fieldName ?? (afterPrimaryFrames ? "SYLT" : "USLT"),
                                                        descriptor: frame.description, text: frame.text, languageCode: frame.languageCode)
            collect(field, afterPrimaryFrames: afterPrimaryFrames, at: offset)
        }

        mutating func collect(_ field: EmbeddedLyricField, afterPrimaryFrames: Bool, at offset: Int) {
            fields.append(field)
            if field.role == .original {
                if firstOffset[field.text] == nil { firstOffset[field.text] = offset }
                if afterPrimaryFrames {
                    alternateFrames.append(field)
                    return
                }
            }
            applyID3LyricsFrame(field, to: &self)
        }

        mutating func collectUserText(_ pair: (String, String), at offset: Int) {
            if let field = ID3EmbeddedLyrics.userField(name: pair.0, text: pair.1) {
                collect(field, afterPrimaryFrames: field.languageCode == nil, at: offset)
            } else {
                applyID3UserText(pair, to: &self)
            }
        }

        mutating func resolveLyrics() {
            // Resolve the role of SYLT against USLT before ordering the eligible originals.
            for frame in alternateFrames { applyID3SynchronizedLyricsFrame(frame, to: &self) }
            let offsets = firstOffset
            lyricsVariants.sort { offsets[$0.text, default: .max] < offsets[$1.text, default: .max] }
            guard let chosen = EmbeddedLyricsVariantPolicy.preferred(
                in: lyricsVariants, priority: EmbeddedLyricsVariantPriority.current()
            ) else { return }
            lyricsText = chosen.text
            lyricsLanguageCode = chosen.languageCode ?? lyricsLanguageCode
            if let language = chosen.languageCode { languageTaggedLyrics[language] = chosen.text }
        }
    }

    private struct ID3Picture {
        var type: Int
        var data: Data
    }

    private static func parseID3Metadata(from data: Data) -> ID3NativeMetadata? {
        var pictures: [ID3Picture] = []
        var result = ID3NativeMetadata()
        var ordinal = 0
        lazy var duration = ID3EmbeddedLyrics.mpegFrameDuration(in: data)
        ID3EmbeddedLyrics.visitFrames(in: data) { name, raw, flags, version in
            defer { ordinal += 1 }
            guard let body = ID3EmbeddedLyrics.decodedBody(raw, version: version, flags: flags) else { return }
            if name == "APIC" || name == "PIC" {
                if let picture = parseID3PictureFrame(body, isV22PIC: name == "PIC") { pictures.append(picture) }
                return
            }
            let isSynchronized = name == "SYLT" || name == "SLT"
            let isUserText = name == "TXXX" || name == "TXX"
            let usesFrameClock = isSynchronized && body.count > 4 && body[4] == 1
            let fields = ID3EmbeddedLyrics.fields(frame: name, body: body, mpegFrameDuration: usesFrameClock ? duration : nil)
            for field in fields {
                let isAlternate = isSynchronized || (name != "USLT" && name != "ULT" && field.languageCode == nil)
                result.collect(field, afterPrimaryFrames: isAlternate, at: ordinal)
                ordinal += 1
            }
            if isUserText, fields.isEmpty, let pair = parseID3UserTextFrame(body) {
                applyID3UserText(pair, to: &result)
            }
        }

        result.resolveLyrics()
        let preferred = pictures.first(where: { $0.type == 3 }) ?? pictures.first
        result.coverArtData = preferred?.data
        return result.coverArtData != nil
            || !result.fields.isEmpty
            || result.lyricsText != nil
            || result.translatedLyricsText != nil
            || !result.languageTaggedLyrics.isEmpty
            || !result.languageTaggedTranslations.isEmpty
            || result.replayGainTrackGain != nil
            || result.replayGainTrackPeak != nil
            || result.replayGainAlbumGain != nil
            || result.replayGainAlbumPeak != nil
            ? result
            : nil
    }

    private static func parseID3PictureFrame(_ payload: Data, isV22PIC: Bool) -> ID3Picture? {
        guard payload.count > (isV22PIC ? 5 : 4) else { return nil }
        let encoding = payload[0]
        var cursor = 1

        if isV22PIC {
            cursor += 3 // image format, e.g. JPG/PNG
        } else {
            guard let mimeEnd = firstZeroByte(in: payload, from: cursor) else { return nil }
            cursor = mimeEnd + 1
        }

        guard cursor < payload.count else { return nil }
        let pictureType = Int(payload[cursor])
        cursor += 1

        guard let imageStart = encodedStringTerminatorEnd(in: payload, from: cursor, encoding: encoding),
              imageStart < payload.count else {
            return nil
        }

        let rawImage = payload.subdata(in: imageStart..<payload.count)
        guard let imageData = normalizedEmbeddedImageData(rawImage) else { return nil }
        return ID3Picture(type: pictureType, data: imageData)
    }

    private struct ID3LyricsFrame {
        let text: String
        let languageCode: String?
        let description: String
    }

    private static func parseID3SynchronizedLyricsFrame(_ payload: Data) -> ID3LyricsFrame? {
        guard let frame = ID3SynchronizedLyricsParser.parse(payload) else { return nil }
        return ID3LyricsFrame(
            text: frame.text,
            languageCode: frame.languageCode,
            description: frame.descriptor
        )
    }

    /// 带时间轴的一帧是同一首歌原文的又一份：USLT 是纯文本时不论写的什么语言都算（SYLT 的语言常常
    /// 照默认填），USLT 本身也带时间轴时只有同一种语言（或没写语言）才算，另一种语言的照旧当译文候选。
    /// 哪一份显示由 `parseID3Metadata` 最后按设置挑（默认时间轴更细的胜出）。
    private static func applyID3SynchronizedLyricsFrame(
        _ frame: EmbeddedLyricField,
        to metadata: inout ID3NativeMetadata
    ) {
        guard let existing = metadata.lyricsText else {
            applyID3LyricsFrame(frame, to: &metadata)
            return
        }
        let sameLanguage = frame.languageCode == nil
            || metadata.lyricsLanguageCode == nil
            || frame.languageCode == metadata.lyricsLanguageCode
        guard sameLanguage || LyricsFormat.detect(existing) == .plain else {
            applyID3LyricsFrame(frame, to: &metadata)
            return
        }
        if metadata.lyricsVariants.isEmpty {
            EmbeddedLyricsVariantPolicy.append(
                existing,
                languageCode: metadata.lyricsLanguageCode,
                to: &metadata.lyricsVariants
            )
        }
        EmbeddedLyricsVariantPolicy.append(frame.text, languageCode: frame.languageCode, to: &metadata.lyricsVariants)
    }

    private static func applyID3LyricsFrame(
        _ frame: EmbeddedLyricField,
        to metadata: inout ID3NativeMetadata
    ) {
        if frame.role == .romanization { return }
        if frame.role == .translation {
            let languageCode = frame.languageCode
            if metadata.translatedLyricsText == nil {
                metadata.translatedLyricsText = frame.text
                metadata.translatedLyricsLanguageCode = languageCode
            } else if metadata.translatedLyricsText == frame.text,
                      metadata.translatedLyricsLanguageCode == nil {
                metadata.translatedLyricsLanguageCode = languageCode
            }
            if let languageCode {
                metadata.languageTaggedTranslations[languageCode] = frame.text
            }
            return
        }

        if metadata.lyricsText == nil {
            metadata.lyricsText = frame.text
            metadata.lyricsLanguageCode = frame.languageCode
            if let languageCode = frame.languageCode {
                metadata.languageTaggedLyrics[languageCode] = frame.text
            }
            EmbeddedLyricsVariantPolicy.append(frame.text, languageCode: frame.languageCode, to: &metadata.lyricsVariants)
            return
        }

        // 同一种语言（或没写语言）的又一帧是同一首歌原文的又一份，记成候选，最后按设置挑。
        // 以前这一帧直接丢掉，文件里先写的那份总是胜出。
        if frame.languageCode == nil || frame.languageCode == metadata.lyricsLanguageCode {
            if metadata.lyricsVariants.isEmpty, let existing = metadata.lyricsText {
                EmbeddedLyricsVariantPolicy.append(
                    existing,
                    languageCode: metadata.lyricsLanguageCode,
                    to: &metadata.lyricsVariants
                )
            }
            EmbeddedLyricsVariantPolicy.append(frame.text, languageCode: frame.languageCode, to: &metadata.lyricsVariants)
            return
        }

        guard frame.text != metadata.lyricsText,
              let languageCode = frame.languageCode,
              languageCode != metadata.lyricsLanguageCode else { return }
        // A second USLT language is not necessarily a translation: it may be
        // an alternate original, romanization, or another vocal layer. Keep it
        // language-qualified and let the document-level source/target policy
        // decide whether it is selectable as an authored translation.
        metadata.languageTaggedLyrics[languageCode] = frame.text
    }

    private static func parseID3UserTextFrame(_ payload: Data) -> (String, String)? {
        guard payload.count >= 3 else { return nil }
        let encoding = payload[0]
        guard let valueStart = encodedStringTerminatorEnd(
            in: payload,
            from: 1,
            encoding: encoding
        ), valueStart < payload.count else {
            return nil
        }
        let terminatorLength = (encoding == 1 || encoding == 2) ? 2 : 1
        let descriptionEnd = valueStart - terminatorLength
        guard descriptionEnd >= 1 else { return nil }
        let description = TextEncodingRepair.decodeID3Text(
            payload.subdata(in: 1..<descriptionEnd),
            encodingByte: encoding
        )
        let value = TextEncodingRepair.decodeID3Text(
            payload.subdata(in: valueStart..<payload.count),
            encodingByte: encoding
        )
        guard let description, let value, !description.isEmpty, !value.isEmpty else {
            return nil
        }
        return (description, value)
    }

    private static func applyID3UserText(
        _ pair: (String, String),
        to metadata: inout ID3NativeMetadata
    ) {
        let description = pair.0.lowercased()
        switch description {
        case "replaygain_track_gain":
            metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? parseReplayGainDB(pair.1)
        case "replaygain_track_peak":
            metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? Double(pair.1)
        case "replaygain_album_gain":
            metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? parseReplayGainDB(pair.1)
        case "replaygain_album_peak":
            metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? Double(pair.1)
        default: break
        }
    }

    private static func encodedStringTerminatorEnd(in data: Data, from start: Int, encoding: UInt8) -> Int? {
        guard start <= data.count else { return nil }
        if encoding == 1 || encoding == 2 {
            guard start + 1 <= data.count else { return nil }
            // UTF-16 的代码单元两字节一个、从 `start` 起算, 结束符只会落在偶数偏移上。
            // 逐字节找会把「末字符的高位 0 + 结束符」认成结束(如 ASCII 描述的 TXXX),
            // 值、封面、歌词就整体错开一个字节。
            var i = start
            while i + 1 < data.count {
                if data[i] == 0, data[i + 1] == 0 {
                    return i + 2
                }
                i += 2
            }
            return nil
        }
        guard let end = firstZeroByte(in: data, from: start) else { return nil }
        return end + 1
    }

    private static func normalizedEmbeddedImageData(_ data: Data) -> Data? {
        if isSupportedImageData(data) { return data }

        for signature in embeddedImageSignatures {
            if let range = data.range(of: signature, options: [], in: data.startIndex..<data.endIndex),
               range.lowerBound < min(data.count, 64) {
                let sliced = data.subdata(in: range.lowerBound..<data.endIndex)
                if isSupportedImageData(sliced) { return sliced }
            }
        }
        return nil
    }

    private static let embeddedImageSignatures: [Data] = [
        Data([0xFF, 0xD8, 0xFF]), // JPEG
        Data([0x89, 0x50, 0x4E, 0x47]), // PNG
        Data("GIF8".utf8),
        Data("RIFF".utf8),
        Data("BM".utf8)
    ]

    private static func isSupportedImageData(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        if data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF { return true }
        if data.count >= 8,
           data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47,
           data[4] == 0x0D, data[5] == 0x0A, data[6] == 0x1A, data[7] == 0x0A { return true }
        if asciiString(data, start: 0, length: 4) == "GIF8" { return true }
        if data.count >= 12,
           asciiString(data, start: 0, length: 4) == "RIFF",
           asciiString(data, start: 8, length: 4) == "WEBP" { return true }
        if data[0] == 0x42, data[1] == 0x4D { return true }
        return false
    }

    private static func firstZeroByte(in data: Data, from start: Int) -> Int? {
        guard start < data.count else { return nil }
        return data[start..<data.count].firstIndex(of: 0)
    }


    private static func applyFLACFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard fileExtension.lowercased() == "flac",
              let flac = parseFLACMetadata(from: data) else {
            return
        }

        applyFLACFallback(to: &metadata, parsed: flac)
    }

    private static func applyFLACFallback(to metadata: inout Metadata, parsed flac: FLACNativeMetadata) {
        if metadata.duration == nil || (metadata.duration ?? 0) <= 0 {
            metadata.duration = flac.duration
        }
        metadata.sampleRate = metadata.sampleRate ?? flac.sampleRate
        metadata.bitDepth = metadata.bitDepth ?? flac.bitDepth
        metadata.title = metadata.title ?? flac.title
        if let artists = flac.sourceArtistNames {
            metadata.sourceArtistNames = artists
            metadata.artist = artists.count > 1
                ? artists.joined(separator: "; ")
                : (metadata.artist ?? artists.first)
        } else {
            metadata.artist = metadata.artist ?? flac.artist
        }
        metadata.albumTitle = metadata.albumTitle ?? flac.albumTitle
        metadata.albumArtist = metadata.albumArtist ?? flac.albumArtist
        metadata.contentMetadata = SongContentMetadata.filling(
            releaseType: flac.releaseType, albumVersion: flac.albumVersion, artistCredits: flac.artistCredits, into: metadata.contentMetadata
        )
        metadata.trackNumber = metadata.trackNumber ?? flac.trackNumber
        metadata.discNumber = metadata.discNumber ?? flac.discNumber
        metadata.year = metadata.year ?? flac.year
        // AVFoundation can expose only one of the repeated Vorbis comments.
        // The native reader owns the complete set, just as it does for artists.
        metadata.genre = GenreTagValues.names(in: flac.genre).count > 1
            ? flac.genre
            : (metadata.genre ?? flac.genre)
        metadata.mergeLyricFields(flac.fields)
        metadata.mergeEmbeddedLyrics(
            flac.lyricsText,
            languageCode: flac.lyricsLanguageCode,
            variants: flac.lyricsVariants
        )
        if metadata.translatedLyricsText == nil {
            metadata.translatedLyricsText = flac.translatedLyricsText
            metadata.translatedLyricsLanguageCode = flac.translatedLyricsLanguageCode
        } else if metadata.translatedLyricsText == flac.translatedLyricsText,
                  metadata.translatedLyricsLanguageCode == nil {
            metadata.translatedLyricsLanguageCode = flac.translatedLyricsLanguageCode
        }
        metadata.languageTaggedLyrics.merge(flac.languageTaggedLyrics) { current, _ in current }
        metadata.languageTaggedTranslations.merge(flac.languageTaggedTranslations) {
            current, _ in current
        }
        metadata.coverArtData = metadata.coverArtData ?? flac.coverArtData
        metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? flac.replayGainTrackGain
        metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? flac.replayGainTrackPeak
        metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? flac.replayGainAlbumGain
        metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? flac.replayGainAlbumPeak
    }

    private static func readPrefix(from url: URL, byteCount: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: byteCount)) ?? Data()
    }

    private static func readExpandableContainerHead(
        from url: URL,
        fileExtension: String
    ) -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            return Data()
        }
        var data = readPrefix(
            from: url,
            byteCount: RemoteMetadataReadPolicy.initialReadSize(fileSize: fileSize)
        )
        while let expanded = EmbeddedTagMetadataParser.expandedHeadReadSize(
            fileSize: fileSize,
            currentData: data,
            fileExtension: fileExtension
        ) {
            let replacement = readPrefix(from: url, byteCount: expanded)
            guard replacement.count > data.count else { break }
            data = replacement
        }
        return data
    }

    private static func readExpandableContainerTail(
        from url: URL,
        fileExtension: String
    ) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }

        func readTail(byteCount: Int) -> Data? {
            let bounded = min(Int(clamping: fileSize), max(0, byteCount))
            guard bounded > 0 else { return nil }
            try? handle.seek(toOffset: fileSize - UInt64(bounded))
            return try? handle.read(upToCount: bounded)
        }

        guard var data = readTail(
            byteCount: RemoteMetadataReadPolicy.initialContainerTailByteCount
        ) else {
            return nil
        }
        if let expanded = EmbeddedTagMetadataParser.expandedTailReadSize(
            fileSize: Int64(clamping: fileSize),
            currentData: data,
            fileExtension: fileExtension
        ), expanded > data.count,
           let replacement = readTail(byteCount: expanded),
           replacement.count > data.count {
            data = replacement
        }
        return data
    }

    private static func readFLACMetadataPrefix(
        from url: URL,
        fileExtension: String
    ) -> Data {
        guard fileExtension.lowercased() == "flac",
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            return Data()
        }

        var data = readPrefix(
            from: url,
            byteCount: RemoteMetadataReadPolicy.initialReadSize(fileSize: fileSize)
        )
        while let expandedByteCount = RemoteMetadataReadPolicy.expandedFLACReadSize(
            fileSize: fileSize,
            currentData: data
        ) {
            let expanded = readPrefix(from: url, byteCount: expandedByteCount)
            guard expanded.count > data.count else { break }
            data = expanded
        }
        return data
    }

    private struct FLACNativeMetadata {
        var releaseType: String?
        var albumVersion: String?
        var artistCredits: [TrackArtistCredit]?
        var title: String?
        var artist: String?
        var sourceArtistNames: [String]?
        var albumTitle: String?
        var albumArtist: String?
        var trackNumber: Int?
        var discNumber: Int?
        var year: Int?
        var genre: String?
        var duration: TimeInterval?
        var coverArtData: Data?
        var sampleRate: Int?
        var bitDepth: Int?
        var replayGainTrackGain: Double?
        var replayGainTrackPeak: Double?
        var replayGainAlbumGain: Double?
        var replayGainAlbumPeak: Double?
        var lyricsText: String?
        var lyricsLanguageCode: String?
        var translatedLyricsText: String?
        var translatedLyricsLanguageCode: String?
        var languageTaggedLyrics: [String: String] = [:]
        var languageTaggedTranslations: [String: String] = [:]
        var lyricsVariants: [EmbeddedLyricsVariant] = []

        var fields: [EmbeddedLyricField] = []

    }

    private static func parseFLACMetadata(from data: Data) -> FLACNativeMetadata? {
        guard let flacOffset = findFLACSignature(in: data) else { return nil }

        var result = FLACNativeMetadata()
        var cursor = flacOffset + 4

        while cursor + 4 <= data.count {
            let header = data[cursor]
            let isLastBlock = (header & 0x80) != 0
            let blockType = header & 0x7F
            let length = readUInt24BE(data, at: cursor + 1)
            let bodyStart = cursor + 4
            let bodyEnd = bodyStart + length
            guard length >= 0, bodyEnd >= bodyStart, bodyEnd <= data.count else { break }

            let block = data.subdata(in: bodyStart..<bodyEnd)
            switch blockType {
            case 0:
                applyFLACStreamInfo(block, to: &result)
            case 4:
                applyVorbisComments(block, to: &result)
            case 6:
                if result.coverArtData == nil {
                    result.coverArtData = parseFLACPicture(block)
                }
            default:
                break
            }

            cursor = bodyEnd
            if isLastBlock {
                if result.artistCredits == nil { result.artistCredits = [] }
                break
            }
        }

        return result.duration != nil
            || result.artistCredits != nil
            || result.title != nil
            || result.artist != nil
            || result.albumTitle != nil
            || result.lyricsText != nil
            || result.translatedLyricsText != nil
            || !result.languageTaggedLyrics.isEmpty
            || !result.languageTaggedTranslations.isEmpty
            || result.coverArtData != nil
            ? result
            : nil
    }

    private static func findFLACSignature(in data: Data) -> Int? {
        let signature = Data([0x66, 0x4C, 0x61, 0x43]) // fLaC
        if data.count >= 4, Data(data[0..<4]) == signature {
            return 0
        }

        if data.count >= 10,
           data[0] == 0x49, data[1] == 0x44, data[2] == 0x33,
           let id3End = readID3v2Length(data),
           id3End + 4 <= data.count,
           Data(data[id3End..<(id3End + 4)]) == signature {
            return id3End
        }

        let searchEnd = min(data.count, 64 * 1024)
        return data.range(of: signature, options: [], in: 0..<searchEnd)?.lowerBound
    }

    private static func readID3v2Length(_ data: Data) -> Int? {
        guard data.count >= 10 else { return nil }
        let size = (Int(data[6] & 0x7F) << 21)
            | (Int(data[7] & 0x7F) << 14)
            | (Int(data[8] & 0x7F) << 7)
            | Int(data[9] & 0x7F)
        let hasFooter = (data[5] & 0x10) != 0
        return 10 + size + (hasFooter ? 10 : 0)
    }

    private static func applyFLACStreamInfo(_ block: Data, to result: inout FLACNativeMetadata) {
        guard block.count >= 18 else { return }

        let sampleRate = (Int(block[10]) << 12)
            | (Int(block[11]) << 4)
            | (Int(block[12]) >> 4)
        let bitDepth = (((Int(block[12]) & 0x01) << 4) | (Int(block[13]) >> 4)) + 1
        let totalSamples = (UInt64(block[13] & 0x0F) << 32)
            | (UInt64(block[14]) << 24)
            | (UInt64(block[15]) << 16)
            | (UInt64(block[16]) << 8)
            | UInt64(block[17])

        if sampleRate > 0 {
            result.sampleRate = sampleRate
            if totalSamples > 0 {
                result.duration = Double(totalSamples) / Double(sampleRate)
            }
        }
        if bitDepth > 0 {
            result.bitDepth = bitDepth
        }
    }

    private static func applyVorbisComments(_ block: Data, to result: inout FLACNativeMetadata) {
        var cursor = 0
        guard let vendorLength = readUInt32LE(block, cursor: &cursor),
              skip(vendorLength, in: block, cursor: &cursor),
              let commentCount = readUInt32LE(block, cursor: &cursor) else {
            return
        }

        var fields: [(key: String, value: Data)] = []
        for _ in 0..<min(commentCount, (block.count - cursor) / 4) {
            guard let length = readUInt32LE(block, cursor: &cursor),
                  cursor + length <= block.count else {
                break
            }
            let raw = block.subdata(in: cursor..<(cursor + length))
            cursor += length
            if let field = EmbeddedTagMetadataParser.vorbisCommentField(raw) { fields.append(field) }
        }
        // 老工具写进来的 GBK / Big5 值不再整条丢掉, 按整块注释判一次编码。
        var comments: [String: [String]] = [:]
        var orderedComments: [(key: String, value: String)] = []
        for (field, value) in zip(fields, TextEncodingRepair.decodeTagValues(fields.map(\.value))) {
            guard let value else { continue }
            let key = field.key.uppercased()
            comments[key, default: []].append(value)
            orderedComments.append((field.key, repairLegacyChineseMojibake(value)))
        }
        let tagMetadata = EmbeddedTagMetadataParser.metadata(fromOrderedTagValues: orderedComments)
        (result.releaseType, result.albumVersion) = (tagMetadata.releaseType, tagMetadata.albumVersion)
        result.artistCredits = tagMetadata.artistCredits

        func first(_ keys: String...) -> String? {
            for key in keys {
                if let value = comments[key]?.first {
                    let repaired = repairLegacyChineseMojibake(value.trimmingCharacters(in: .whitespacesAndNewlines))
                    if let cleaned = repaired.nilIfEmpty { return cleaned }
                }
            }
            return nil
        }

        func all(_ keys: String...) -> [String] {
            var result: [String] = []
            for key in keys {
                for value in comments[key] ?? [] {
                    let repaired = repairLegacyChineseMojibake(
                        value.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    guard let cleaned = repaired.nilIfEmpty,
                          !result.contains(where: {
                            $0.compare(
                                cleaned,
                                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
                            ) == .orderedSame
                          }) else { continue }
                    result.append(cleaned)
                }
            }
            return result
        }

        result.title = result.title ?? first("TITLE")
        let artists = all("ARTIST")
        result.sourceArtistNames = artists.isEmpty ? nil : artists
        if artists.count > 1 {
            result.artist = artists.joined(separator: "; ")
        } else {
            result.artist = result.artist
                ?? artists.first
                ?? tagMetadata.albumArtist
        }
        result.albumTitle = result.albumTitle ?? first("ALBUM")
        result.albumArtist = result.albumArtist ?? tagMetadata.albumArtist
        result.trackNumber = result.trackNumber ?? leadingInt(first("TRACKNUMBER", "TRACK"))
        result.discNumber = result.discNumber ?? leadingInt(first("DISCNUMBER", "DISC"))
        result.year = result.year ?? parseYear(first("DATE", "YEAR"))
        result.genre = result.genre ?? tagMetadata.genre
        result.fields.append(contentsOf: tagMetadata.lyricFields)
        if let chosen = EmbeddedLyricsVariantPolicy.merge(tagMetadata.lyrics, languageCode: tagMetadata.lyricsLanguageCode,
            variants: tagMetadata.lyricsVariants, current: result.lyricsText, currentLanguage: result.lyricsLanguageCode,
            into: &result.lyricsVariants, preferringIncomingOrder: false) {
            result.lyricsText = chosen.text
            result.lyricsLanguageCode = chosen.languageCode ?? result.lyricsLanguageCode
        }
        if result.translatedLyricsText == nil {
            result.translatedLyricsText = tagMetadata.translatedLyrics
            result.translatedLyricsLanguageCode = tagMetadata.translatedLyricsLanguageCode
        } else if result.translatedLyricsText == tagMetadata.translatedLyrics,
                  result.translatedLyricsLanguageCode == nil {
            result.translatedLyricsLanguageCode = tagMetadata.translatedLyricsLanguageCode
        }
        result.languageTaggedLyrics.merge(tagMetadata.languageTaggedLyrics) {
            current, _ in current
        }
        result.languageTaggedTranslations.merge(tagMetadata.languageTaggedTranslations) {
            current, _ in current
        }
        result.replayGainTrackGain = result.replayGainTrackGain ?? parseReplayGainDB(first("REPLAYGAIN_TRACK_GAIN"))
        result.replayGainTrackPeak = result.replayGainTrackPeak ?? Double(first("REPLAYGAIN_TRACK_PEAK") ?? "")
        result.replayGainAlbumGain = result.replayGainAlbumGain ?? parseReplayGainDB(first("REPLAYGAIN_ALBUM_GAIN"))
        result.replayGainAlbumPeak = result.replayGainAlbumPeak ?? Double(first("REPLAYGAIN_ALBUM_PEAK") ?? "")
    }

    static func completeFLACPicture(_ block: Data) -> Data? {
        guard let image = parseFLACPicture(block), SourceArtworkDataValidator.isRecognizedImage(image) else { return nil }
        return image
    }

    private static func parseFLACPicture(_ block: Data) -> Data? {
        var cursor = 0
        guard readUInt32BE(block, cursor: &cursor) != nil,
              let mimeLength = readUInt32BE(block, cursor: &cursor),
              skip(mimeLength, in: block, cursor: &cursor),
              let descriptionLength = readUInt32BE(block, cursor: &cursor),
              skip(descriptionLength, in: block, cursor: &cursor),
              skip(16, in: block, cursor: &cursor),
              let imageLength = readUInt32BE(block, cursor: &cursor),
              imageLength > 0,
              cursor + imageLength <= block.count else {
            return nil
        }
        return block.subdata(in: cursor..<(cursor + imageLength))
    }

    private static func readUInt24BE(_ data: Data, at offset: Int) -> Int {
        guard offset >= 0, offset <= data.count - 3 else { return 0 }
        return (Int(data[offset]) << 16)
            | (Int(data[offset + 1]) << 8)
            | Int(data[offset + 2])
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> Int {
        guard offset >= 0, offset <= data.count - 4 else { return 0 }
        return (Int(data[offset]) << 24)
            | (Int(data[offset + 1]) << 16)
            | (Int(data[offset + 2]) << 8)
            | Int(data[offset + 3])
    }

    private static func readSyncSafeInt(_ data: Data, at offset: Int) -> Int {
        guard offset >= 0, offset <= data.count - 4 else { return 0 }
        return (Int(data[offset] & 0x7F) << 21)
            | (Int(data[offset + 1] & 0x7F) << 14)
            | (Int(data[offset + 2] & 0x7F) << 7)
            | Int(data[offset + 3] & 0x7F)
    }

    private static func asciiString(_ data: Data, start: Int, length: Int) -> String? {
        guard start >= 0, length >= 0, start <= data.count, length <= data.count - start else {
            return nil
        }
        return String(data: data.subdata(in: start..<(start + length)), encoding: .isoLatin1)
    }

    private static func readUInt32LE(_ data: Data, cursor: inout Int) -> Int? {
        guard cursor + 4 <= data.count else { return nil }
        let value = Int(data[cursor])
            | (Int(data[cursor + 1]) << 8)
            | (Int(data[cursor + 2]) << 16)
            | (Int(data[cursor + 3]) << 24)
        cursor += 4
        return value
    }

    private static func readUInt32BE(_ data: Data, cursor: inout Int) -> Int? {
        guard cursor + 4 <= data.count else { return nil }
        let value = (Int(data[cursor]) << 24)
            | (Int(data[cursor + 1]) << 16)
            | (Int(data[cursor + 2]) << 8)
            | Int(data[cursor + 3])
        cursor += 4
        return value
    }

    private static func skip(_ byteCount: Int, in data: Data, cursor: inout Int) -> Bool {
        guard byteCount >= 0, cursor + byteCount <= data.count else { return false }
        cursor += byteCount
        return true
    }

    private static func leadingInt(_ value: String?) -> Int? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(String(digits))
    }

    private static func parseYear(_ value: String?) -> Int? {
        guard let value else { return nil }
        let digits = value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4)
        return digits.count == 4 ? Int(String(digits)) : nil
    }

    /// Parse ReplayGain dB string like "-7.43 dB" or "+3.21 dB" to Double
    private static func parseReplayGainDB(_ value: String?) -> Double? {
        guard let value else { return nil }
        let cleaned = value
            .replacingOccurrences(of: " dB", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespaces)
        return Double(cleaned)
    }

    private static func decodedText(_ value: Any?) -> String? {
        if let text = value as? String {
            return repairLegacyChineseMojibake(text).nilIfEmpty
        }

        if let data = value as? Data {
            return decodeTextData(data)?.nilIfEmpty
        }

        return nil
    }

    private static func decodeTextData(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }

        // ID3 text frames may carry a leading text encoding byte.
        let firstByte = data[data.startIndex]
        if [0, 1, 2, 3].contains(firstByte),
           let decoded = TextEncodingRepair.decodeID3Text(
               Data(data.dropFirst()),
               encodingByte: firstByte
           ) {
            return decoded
        }

        guard let decoded = TextEncodingRepair.bestDecoding(
            of: data,
            encodings: TextEncodingRepair.legacyTextEncodings
        ) else {
            return nil
        }
        return repairLegacyChineseMojibake(decoded)
    }

    static func repairLegacyChineseMojibake(_ text: String) -> String {
        MediaMetadataTextRepair.repairedTagValue(text)
    }
}

#if DEBUG
extension FileMetadataReader {
    /// `PRIMUSE_DEBUG_METADATA_PARITY=<目录>`: 目录里每个 MP3/M4A 按补读时的输入(MP3 取前 256 KB,
    /// M4A 取 ftyp+moov), 分别走不开 AVFoundation 的快路径与原来的 AVFoundation 路径, 逐项对比
    /// 最终结果与耗时, 写进同目录的 `metadata-parity.txt`。改快路径时拿真实文件对照用。
    static func writeNativeParityReportIfRequested() async {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_METADATA_PARITY"],
              !path.isEmpty else { return }
        try? await Task.sleep(for: .seconds(2))
        let root = URL(fileURLWithPath: path)
        let report = await Task.detached(priority: .utility) { await parityReport(root: root) }.value
        try? report.write(to: root.appendingPathComponent("metadata-parity.txt"), atomically: true, encoding: .utf8)
        plog("🧪 metadata parity report written to \(root.path)")
    }

    private static func parityReport(root: URL) async -> String {
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? [])
            .filter { ["mp3", "m4a", "m4b"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.path < $1.path }
        var lines: [String] = []
        var nativeSeconds = 0.0
        var assetSeconds = 0.0
        var matched = 0, differed = 0, fellBack = 0
        for url in files {
            guard let full = try? Data(contentsOf: url) else { continue }
            let ext = url.pathExtension.lowercased()
            let input = ext == "mp3"
                ? Data(full.prefix(256 * 1024))
                : (ISOBaseMediaMetadataSliceBuilder.makeMetadataFile(head: full, tail: Data()) ?? full)
            let name = url.path.replacingOccurrences(of: root.path + "/", with: "")
            let nativeStart = Date()
            let nativeBase = completeMP3Metadata(from: input, fileExtension: ext)
                ?? completeISOBaseMediaMetadata(from: input, fileExtension: ext)
            let native = nativeBase.map {
                applyingRangeFallbacks(to: $0, data: input, fileExtension: ext, id3TailData: nil)
            }
            let nativeElapsed = Date().timeIntervalSince(nativeStart)
            let assetStart = Date()
            let asset = applyingRangeFallbacks(
                to: await readAssetMetadata(from: input, fileExtension: ext),
                data: input, fileExtension: ext, id3TailData: nil
            )
            let assetElapsed = Date().timeIntervalSince(assetStart)
            guard let native else {
                fellBack += 1
                lines.append("FALLBACK \(name)")
                continue
            }
            nativeSeconds += nativeElapsed
            assetSeconds += assetElapsed
            let differences = parityDifferences(native: native, asset: asset)
            if differences.isEmpty {
                matched += 1
                lines.append(String(format: "OK %@ native=%.1fms asset=%.1fms", name,
                                    nativeElapsed * 1_000, assetElapsed * 1_000))
            } else {
                differed += 1
                lines.append("DIFF \(name)")
                lines.append(contentsOf: differences.map { "    " + $0 })
            }
        }
        lines.insert(String(
            format: "files=%d matched=%d differed=%d fallback=%d native=%.1fms asset=%.1fms",
            files.count, matched, differed, fellBack, nativeSeconds * 1_000, assetSeconds * 1_000
        ), at: 0)
        return lines.joined(separator: "\n") + "\n"
    }

    private static func parityDifferences(native: Metadata, asset: Metadata) -> [String] {
        var result: [String] = []
        func compare<T: Equatable>(_ label: String, _ lhs: T?, _ rhs: T?) {
            if lhs != rhs { result.append("\(label): native=\(lhs.map { "\($0)" } ?? "nil") asset=\(rhs.map { "\($0)" } ?? "nil")") }
        }
        compare("title", native.title, asset.title)
        compare("artist", native.artist, asset.artist)
        compare("sourceArtistNames", native.sourceArtistNames, asset.sourceArtistNames)
        compare("album", native.albumTitle, asset.albumTitle)
        compare("albumArtist", native.albumArtist, asset.albumArtist)
        compare("track", native.trackNumber, asset.trackNumber)
        compare("disc", native.discNumber, asset.discNumber)
        compare("year", native.year, asset.year)
        compare("genre", native.genre, asset.genre)
        compare("sampleRate", native.sampleRate, asset.sampleRate)
        compare("bitDepth", native.bitDepth.flatMap { $0 > 0 ? $0 : nil }, asset.bitDepth.flatMap { $0 > 0 ? $0 : nil })
        compare("codec", native.audioCodec, asset.audioCodec)
        compare("coverBytes", native.coverArtData?.count, asset.coverArtData?.count)
        compare("lyrics", native.lyricsText, asset.lyricsText)
        compare("translation", native.translatedLyricsText, asset.translatedLyricsText)
        compare("rgTrackGain", native.replayGainTrackGain, asset.replayGainTrackGain)
        compare("rgAlbumGain", native.replayGainAlbumGain, asset.replayGainAlbumGain)
        compare("content", native.contentMetadata, asset.contentMetadata)
        let lhsDuration = native.duration ?? 0, rhsDuration = asset.duration ?? 0
        if abs(lhsDuration - rhsDuration) > max(0.5, rhsDuration * 0.01) {
            result.append(String(format: "duration: native=%.3f asset=%.3f", lhsDuration, rhsDuration))
        }
        let lhsRate = native.bitRate ?? 0, rhsRate = asset.bitRate ?? 0
        if abs(lhsRate - rhsRate) > max(2, rhsRate / 50) {
            result.append("bitRate: native=\(lhsRate) asset=\(rhsRate)")
        }
        return result
    }
}
#endif

/// Supplies one bounded remote metadata slice to AVFoundation without a
/// temporary file. The delegate queue is deliberately shared and serial: the
/// backfill service keeps its established three network workers, but range
/// copies requested by AVFoundation are materialized one at a time so several
/// simultaneous songs cannot multiply short-lived allocation peaks.
private final class InMemoryAudioAssetLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let delegateQueue = DispatchQueue(
        label: "com.welape.primuse.metadata-memory-loader",
        qos: .utility
    )

    private let data: Data
    private let contentType: String?

    init(data: Data, contentType: String?) {
        self.data = data
        self.contentType = contentType
        super.init()
    }

    func makeAsset(fileExtension: String) -> AVURLAsset {
        let sanitizedExtension = fileExtension.lowercased().filter { $0.isLetter || $0.isNumber }
        let suffix = sanitizedExtension.isEmpty ? "bin" : sanitizedExtension
        let url = URL(string: "primuse-metadata://memory/\(UUID().uuidString).\(suffix)")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: Self.delegateQueue)
        return asset
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let information = loadingRequest.contentInformationRequest {
            if let contentType {
                information.contentType = contentType
            }
            information.contentLength = Int64(data.count)
            information.isByteRangeAccessSupported = true
        }

        if let request = loadingRequest.dataRequest {
            let requestedOffset = max(request.currentOffset, request.requestedOffset)
            if requestedOffset >= 0, requestedOffset < Int64(data.count) {
                let start = Int(requestedOffset)
                let available = data.count - start
                let length = request.requestsAllDataToEndOfResource
                    ? available
                    : min(available, max(0, request.requestedLength))
                if length > 0 {
                    request.respond(with: data.subdata(in: start..<(start + length)))
                }
            }
        }

        loadingRequest.finishLoading()
        return true
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
