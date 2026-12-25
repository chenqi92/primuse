import Foundation
import PrimuseKit

/// Three-tier lyrics loader shared by NowPlayingView and desktop lyrics:
/// Tier 1: MetadataAssetStore disk cache; Tier 2: local audio sidecar; Tier 3: source connector.
@MainActor
enum LyricsLoader {
    private static let sourceRefreshCoordinator = LyricsSourceRefreshCoordinator()

    enum AuthoritativeSourceRead: Sendable {
        case content(String)
        case absent
        case unavailable
    }

    /// Revalidates only against the source server's own lyrics document. It
    /// never enters the title-based online scraping path used by ordinary
    /// first-load fallback, so an explicit source reload cannot mis-attribute
    /// another song's lyrics.
    /// - Parameter replacingUserTranscript: 用户确认过用服务器上的换掉自己编辑、导入的那份(#461)。
    static func refreshFromSource(
        for song: Song,
        sourceType: MusicSourceType?,
        sourceManager: SourceManager,
        cachedDocument: [LyricLine]? = nil,
        trigger: LyricsSourceRefreshTrigger,
        replacingUserTranscript: Bool = false
    ) async -> LyricsSourceRefreshResult {
        guard LyricsAuthoritativeSourcePolicy.supportsServerDocument(sourceType) else {
            return .unsupported
        }

        let connector: any MusicSourceConnector
        do {
            connector = try await sourceManager.auxiliaryConnector(for: song)
        } catch {
            return .failedPreservingCache
        }
        guard let server = connector as? any ServerLyricsConnector,
              server.serverLyricsCapabilities.canRead else {
            return .unsupported
        }

        return await refreshFromResolvedServer(
            for: song,
            server: server,
            cachedDocument: cachedDocument,
            trigger: trigger,
            replacingUserTranscript: replacingUserTranscript && trigger == .explicit
        )
    }

    /// 存储管理里「下载全部封面和歌词」用(#346):只从音乐源本身取,不按歌名去找在线歌词。
    /// 服务器源读服务器给的歌词(服务器那份乱码时照旧联网换一份能读的);文件类的源读同目录的
    /// `.lrc` 等字幕文件。`load` 不能直接用:服务器说没有歌词时它会按歌名在线兜底。
    enum SourceProvidedCacheResult: Sendable {
        case saved, absent, unsupported, failed
    }

    static func cacheSourceProvidedLyrics(for song: Song, sourceManager: SourceManager) async -> SourceProvidedCacheResult {
        guard !PodcastPlaybackSong.isEpisode(song),
              song.sourceID != AppleMusicLibraryIdentity.sourceID else { return .unsupported }
        guard let connector = try? await sourceManager.auxiliaryConnector(for: song),
              !Task.isCancelled else { return .failed }
        if let server = connector as? any ServerLyricsConnector {
            guard server.serverLyricsCapabilities.canRead else { return .unsupported }
            switch await refreshFromResolvedServer(for: song, server: server, trigger: .initial) {
            case .updated, .unchanged:
                return MetadataAssetStore.shared.hasCachedLyricsFile(forSongID: song.id) ? .saved : .failed
            case .emptyPreservingCache:
                return MetadataAssetStore.shared.hasConfirmedSourceLyricsAbsence(for: song) ? .absent : .failed
            default:
                return .failed
            }
        }
        let lines = await load(for: song, sourceManager: sourceManager, allowsAutomaticOnlineLyrics: false)
        return !lines.isEmpty && MetadataAssetStore.shared.hasCachedLyricsFile(forSongID: song.id) ? .saved : .failed
    }

    /// Routes every server-document fetch, including ordinary cache misses,
    /// through the same per-source/song single-flight coordinator.
    static func refreshFromResolvedServer(
        for song: Song,
        server: any ServerLyricsConnector,
        cachedDocument: [LyricLine]? = nil,
        trigger: LyricsSourceRefreshTrigger,
        replacingUserTranscript: Bool = false
    ) async -> LyricsSourceRefreshResult {
        guard server.serverLyricsCapabilities.canRead else { return .unsupported }

        let currentDocument: [LyricLine]?
        if let cachedDocument {
            currentDocument = cachedDocument
        } else {
            currentDocument = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id)
        }
        guard currentDocument?.first?.documentIsLocalOverride != true || replacingUserTranscript else {
            return .failedPreservingCache
        }
        // 有声内容的文字稿:服务器上的外部稿换掉本机生成的,哪怕生成的是逐字的(#461)。
        let supersedesCachedDocument = SpokenTranscriptPrecedencePolicy
            .automaticServerDecision(current: currentDocument) == .replace
        let songID = song.id
        let sourcePath = song.filePath
        let capturedFingerprint = currentDocument.map {
            LyricsDocumentFingerprint(lines: $0)
        }
        // 来源标签写这台服务器的类型(Navidrome、Jellyfin、飞牛…)(#357)。
        let serverSource = AppServices.shared.sourcesStore.source(id: song.sourceID)
            .map { LyricsDocumentSource.server($0.type.rawValue) }

        return await sourceRefreshCoordinator.refresh(
            key: LyricsSourceRefreshKey(sourceID: song.sourceID, songID: songID),
            currentDocument: currentDocument,
            trigger: trigger,
            fetch: {
                let response = await server.readServerLyrics(for: sourcePath)
                try Task.checkCancellation()
                switch response {
                case .content, .document:
                    await MetadataAssetStore.shared.clearSourceLyricsAbsence(songID: songID)
                case .absent:
                    await MetadataAssetStore.shared.recordSourceLyricsAbsence(for: song)
                    return nil
                case .unavailable:
                    throw SourceError.connectionFailed("Lyrics source unavailable")
                }
                let parsed = response.lines
                guard !parsed.isEmpty else { return nil }
                guard let usable = await usableServerDocument(
                    serverSource?.stamped(parsed) ?? parsed,
                    for: song,
                    cachedDocument: currentDocument,
                    trigger: trigger
                ) else { return nil }
                // 修乱码时换成了在线那份就留着在线的来源;修复时丢了记号的补回服务器。
                guard LyricsDocumentSource.of(usable) == nil, let serverSource else { return usable }
                return serverSource.stamped(usable)
            },
            replace: { lines in
                // 用户点了「从源重新读取」是对这首歌的明确动作，可以解除清空；自动核对不行。
                let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                    lines,
                    forSongID: songID,
                    expectedFingerprint: capturedFingerprint,
                    force: trigger != .automatic || supersedesCachedDocument,
                    preservingSelection: trigger != .explicit,
                    origin: trigger == .explicit ? .user : .sourceDocument
                )
                if wrote {
                    await MainActor.run {
                        NotificationCenter.default.post(
                            name: .primuseLyricsDidChange,
                            object: songID
                        )
                    }
                }
                return wrote
            }
        )
    }

    /// 服务端把 GBK / Big5 歌词当 UTF-8 解坏了(`LossyDecodedLyricsRepair`)时, 那份文字不能显示,
    /// 也不能写进缓存。先拿已经存着的干净歌词验证还原 —— 之前还原过的就是它, 不用再上网; 对不上
    /// 也留着它。没有干净的缓存才去在线歌词源取一份(条件和服务端没有歌词时的在线兜底一样):
    /// 逐行对得上就用服务端的时间轴配上原文, 对不上就用在线那份。
    nonisolated static func usableServerDocument(
        _ parsed: [LyricLine], for song: Song, cachedDocument: [LyricLine]?, trigger: LyricsSourceRefreshTrigger,
        settings: ScraperSettings? = nil, allowsAutomaticInternetRequests: Bool? = nil,
        fetchOnline: (@Sendable () async -> [LyricLine]?)? = nil
    ) async -> [LyricLine]? {
        guard LossyDecodedLyricsRepair.isDamaged(parsed) else { return parsed }
        if let cachedDocument, !cachedDocument.isEmpty, !LossyDecodedLyricsRepair.isDamaged(cachedDocument) {
            if let restored = LossyDecodedLyricsRepair.restored(parsed, using: cachedDocument) { return restored }
            plog("📜 server lyrics for '\(song.title)' are lossily decoded upstream; keeping the clean cache")
            return cachedDocument
        }
        var online: [LyricLine]?
        var asksOnline = await songAcceptsAutomaticOnlineLyrics(song)
            && AutomaticOnlineLyricsGate.allowsAutomaticFetch(settings: settings ?? ScraperSettings.load())
        if asksOnline {
            if let allowsAutomaticInternetRequests {
                asksOnline = allowsAutomaticInternetRequests
            } else {
                await NetworkMonitor.shared.waitForInitialPath()
                asksOnline = await NetworkMonitor.shared.allowsAutomaticInternetRequests
            }
        }
        if asksOnline, trigger == .automatic { asksOnline = await AutomaticOnlineLyricsLedger.shared.shouldAttempt(songID: song.id) }
        if asksOnline {
            online = if let fetchOnline { await fetchOnline() } else {
                await AppServices.shared.scraperService.fetchOnlineLyrics(
                    title: song.title, artist: song.artistName, album: song.albumTitle,
                    duration: song.duration > 0 ? song.duration : nil
                )
            }
        }
        if let usable = LossyDecodedLyricsRepair.usableDocument(parsed, references: online.map { [$0] } ?? []) {
            plog("📜 server lyrics for '\(song.title)' are lossily decoded upstream; repaired (online reference=\(online != nil))")
            return usable
        }
        if let online, !online.isEmpty {
            plog("📜 server lyrics for '\(song.title)' are lossily decoded upstream; using online lyrics")
            return online
        }
        plog("📜 server lyrics for '\(song.title)' are lossily decoded upstream; no usable copy")
        return nil
    }

    /// Loads the closest available representation of the original editable
    /// document. Source text wins so LRC/ELRC metadata and blank lines survive
    /// editing; cached line models remain the offline fallback.
    static func loadEditableText(for song: Song, sourceManager: SourceManager) async -> String {
        if await prefersCachedDocument(for: song),
           let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) {
            return LyricsContentParser.serialize(cached)
        }
        if let sourceText = await loadSourceText(for: song, sourceManager: sourceManager) {
            let normalized = normalizedEditableText(sourceText)
            if LyricsContentParser.isTTML(normalized)
                || LyricsContentParser.isSubtitleDocument(normalized)
                || WordTimedLyricsParser.detect(normalized) != nil
                || LRCWordTimingCompanion.containsCompanionRows(normalized) {
                // The editor is intentionally LRC/ELRC-oriented. Converting
                // TTML and subtitle documents to the shared model keeps their
                // markup out of lyric rows; LyricsWriteback serializes it back
                // to TTML when appropriate, and a save of a read-only subtitle
                // document lands in a new `.lrc` beside it.
                return LyricsContentParser.serialize(LyricsContentParser.parse(normalized))
            }
            return normalized
        }
        return LyricsContentParser.serialize(await load(for: song, sourceManager: sourceManager))
    }

    /// Fetches only the authoritative source document. This deliberately does
    /// not expose transport failures as absence. Callers doing conflict checks
    /// or post-write verification must use `readAuthoritativeSourceText`
    /// directly instead of accepting the local materialized fallback.
    static func loadSourceText(for song: Song, sourceManager: SourceManager) async -> String? {
        switch await readAuthoritativeSourceText(for: song, sourceManager: sourceManager) {
        case .content(let content) where !LossyDecodedLyricsRepair.isDamaged(content):
            return content
        case .content, .absent, .unavailable:
            // 服务端解坏了的原文不交出去, 调用方改用缓存里还原过的那份。
            return locallyMaterializedSourceText(for: song, sourceManager: sourceManager)
        }
    }

    static func readAuthoritativeSourceText(
        for song: Song,
        sourceManager: SourceManager
    ) async -> AuthoritativeSourceRead {
        do {
            let connector = try await sourceManager.auxiliaryConnector(for: song)
            guard !Task.isCancelled else { return .unavailable }

            if let server = connector as? ServerLyricsConnector {
                let capabilities = server.serverLyricsCapabilities
                if capabilities.canRead {
                    switch await server.readServerLyrics(for: song.filePath) {
                    case .document(let lines):
                        return .content(LyricsContentParser.serializeTTML(lines))
                    case .content(let raw)
                        where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                        return .content(TextEncodingRepair.repairedLyricsDocument(raw) ?? raw)
                    case .absent where !capabilities.supportsSiblingSidecarLookup:
                        return .absent
                    case .unavailable where !capabilities.supportsSiblingSidecarLookup:
                        return .unavailable
                    case .content, .absent, .unavailable:
                        break
                    }
                }
                if !capabilities.supportsSiblingSidecarLookup {
                    // The current connector API returns nil both for a missing
                    // document and for transport/authentication failures.
                    return .unavailable
                }
            }

            guard let lyricsFile = try await authoritativeLyricsFile(
                for: song,
                connector: connector,
                evaluatesTimingFirst: true
            ) else { return .absent }
            let data = try await connector.fetchRange(
                path: lyricsFile.path,
                offset: 0,
                length: lyricsFile.size,
                priority: .background
            )
            guard !Task.isCancelled,
                  data.count == Int(lyricsFile.size),
                  let raw = LyricsParser.decodeText(data, label: (lyricsFile.path as NSString).lastPathComponent),
                  !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .unavailable
            }
            return .content(raw)
        } catch let error as SourceError {
            switch error {
            case .pathNotFound, .fileNotFound:
                return .absent
            case .connectionFailed, .credentialUnavailable, .authenticationFailed, .timeout:
                return .unavailable
            }
        } catch {
            return .unavailable
        }
    }

    /// 显示用的歌词:播客、有声书的文稿按这一集 / 这本书的偏移平移时间轴(#320)。
    /// 编辑器、写回、比对缓存仍用 `load` 拿原始时间轴。
    static func loadForDisplay(
        for song: Song,
        sourceManager: SourceManager,
        sourceType: MusicSourceType? = nil
    ) async -> [LyricLine] {
        let lines = await load(for: song, sourceManager: sourceManager, sourceType: sourceType)
        let timed = SpokenWordTranscriptOffsetStore.shared.presenting(lines, for: song)
        return LyricsTrackSelectionStore.shared.presentingDisplayLines(timed, forSongID: song.id)
    }

    /// - Parameter allowsAutomaticOnlineLyrics: 普通源确实没有歌词时是否允许 Tier4 自动在线兜底。
    ///   播放类调用保持默认；歌词编辑器打开时传 false，免得多等一轮网络请求、把在线歌词预填成用户编辑。
    static func load(
        for song: Song, sourceManager: SourceManager, sourceType: MusicSourceType? = nil,
        allowsAutomaticOnlineLyrics: Bool = true
    ) async -> [LyricLine] {
        await UserLyricsSyncStore.shared.prepareForSong(song)
        // 用户清空过：播放页、桌面歌词、锁屏、小组件、车机都显示没有歌词，也不去源里或在线找。
        if await MetadataAssetStore.shared.hasUserClearedLyrics(forSongID: song.id) {
            plog("📜 LyricsLoader songID=\(song.id.prefix(8)) cleared by the listener")
            return []
        }
        let store = MetadataAssetStore.shared
        if let choices = await store.lyricsVersionPreferences(forSongID: song.id) {
            if choices.cleared { return [] }
            if choices.selectedID != nil, !choices.selectedLines.isEmpty { return choices.selectedLines }
        }
        let lines = await resolveLyrics(for: song, sourceManager: sourceManager, sourceType: sourceType,
                                        allowsAutomaticOnlineLyrics: allowsAutomaticOnlineLyrics)
        if await store.hasUserClearedLyrics(forSongID: song.id) { return [] }
        guard let choices = await store.lyricsVersionPreferences(forSongID: song.id) else { return lines }
        if choices.selectedID != nil { return choices.selectedLines }
        return choices.permits(lines) ? lines : []
    }

    private static func resolveLyrics(
        for song: Song, sourceManager: SourceManager, sourceType: MusicSourceType?,
        allowsAutomaticOnlineLyrics: Bool
    ) async -> [LyricLine] {
        if let cached = await MetadataAssetStore.shared.cachedLyricsForPlayback(for: song) {
            guard !Task.isCancelled else { return [] }
            logLoaded(cached, song: song, tier: "Tier1")
            if await MetadataAssetStore.shared.lyricsSourceCollection(forSongID: song.id).selected != nil {
                return cached
            }
            scheduleAutomaticSourceRefresh(
                for: song,
                sourceType: sourceType,
                sourceManager: sourceManager,
                cachedDocument: cached
            )
            scheduleSourceDocumentRecheck(
                for: song,
                sourceType: sourceType,
                sourceManager: sourceManager,
                cachedDocument: cached
            )
            return cached
        }
        let isPinned = readsPinnedDocument(song)
        // 播客单集不在任何音乐源里:文字只来自 feed 里的 `<podcast:transcript>`。
        if PodcastPlaybackSong.isEpisode(song) {
            return await PodcastTranscriptLoader.lines(for: song)
        }

        if song.sourceID == AppleMusicLibraryIdentity.sourceID {
            return await resolveAppleMusicLyrics(
                for: song,
                allowsAutomaticOnlineLyrics: allowsAutomaticOnlineLyrics,
                fetchEmbedded: { await AppServices.shared.appleMusicLibrary.fetchLyrics(for: song) },
                fetchOnline: { await automaticOnlineLyrics(for: song, expectedFingerprint: nil) }
            )
        }
        if song.sourceID == "dlna" {
            guard allowsAutomaticOnlineLyrics, let online = await automaticOnlineLyrics(for: song, expectedFingerprint: nil), !online.isEmpty else { return [] }
            logLoaded(online, song: song, tier: "Tier4-dlna-online")
            return online
        }

        if !isPinned,
           !song.isCueTrack,
           let cachedAudioURL = sourceManager.cachedURL(for: song),
           let lrcURL = SidecarMetadataLoader.findLyrics(for: cachedAudioURL),
           let parsed = SidecarMetadataLoader.loadLyrics(at: lrcURL), !parsed.isEmpty,
           await !MetadataAssetStore.shared.isHiddenLyricsVersion(parsed, forSongID: song.id) {
            guard !Task.isCancelled else { return [] }
            let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                parsed,
                forSongID: song.id,
                expectedFingerprint: nil,
                force: false,
                origin: .sourceDocument
            )
            guard !Task.isCancelled else { return [] }
            let resolved = wrote
                ? parsed
                : await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) ?? parsed
            logLoaded(resolved, song: song, tier: "Tier2")
            scheduleAutomaticSourceRefresh(
                for: song,
                sourceType: sourceType,
                sourceManager: sourceManager,
                cachedDocument: resolved
            )
            return resolved
        }

        // 连接器已解析且不是服务端曲库源时才为 true：只有这种情况下「源里没有歌词」
        // 才是可信结论，可以进入 Tier4 在线兜底。连不上源不算。
        var resolvedPlainSource = false
        do {
            let connector = try await sourceManager.auxiliaryConnector(for: song)
            guard !Task.isCancelled else { return [] }

            // Tier 2.5: 服务端歌词 (Subsonic getLyricsBySongId 等)。服务端不是
            // "同目录 .lrc" 模型, 走 connector 的 ServerLyricsConnector 能力。
            if let server = connector as? ServerLyricsConnector {
                let capabilities = server.serverLyricsCapabilities
                let sourceResult = await refreshFromResolvedServer(
                    for: song,
                    server: server,
                    trigger: .initial
                )
                guard !Task.isCancelled else { return [] }
                if case let .updated(parsed) = sourceResult {
                    logLoaded(parsed, song: song, tier: "Tier2c-server")
                    return parsed
                }
                if sourceResult == .unchanged,
                   let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) {
                    logLoaded(cached, song: song, tier: "Tier2c-server-shared")
                    return cached
                }

                if sourceResult == .failedPreservingCache,
                   let latest = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) {
                    // A concurrent editor/scraper write won the CAS while the
                    // server request was in flight. Never route that conflict
                    // into an online fallback that could overwrite the winner.
                    return latest
                }

                // Only a confirmed source miss (not a transport/CAS failure)
                // may enter the title-based online fallback.
                if sourceResult == .emptyPreservingCache {
                    let onlineCacheSnapshot = await MetadataAssetStore.shared
                        .cachedLyrics(forSongID: song.id)
                    if songAcceptsAutomaticOnlineLyrics(song),
                       let online = await serverFallbackOnlineLyrics(for: song), !online.isEmpty {
                    guard !Task.isCancelled else { return [] }
                    let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                        online,
                        forSongID: song.id,
                        expectedFingerprint: onlineCacheSnapshot.map(
                            LyricsDocumentFingerprint.init(lines:)
                        ),
                        force: false
                    )
                    guard !Task.isCancelled else { return [] }
                    guard wrote else {
                        return await MetadataAssetStore.shared.cachedLyrics(
                            forSongID: song.id
                        ) ?? []
                    }
                    logLoaded(online, song: song, tier: "Tier2d-online")
                    return online
                    }
                }

                // Media-server item IDs are opaque identifiers, not directory
                // paths. Never turn `/items/{id}` into a sibling `.lrc` fetch.
                if !capabilities.supportsSiblingSidecarLookup {
                    return []
                }
            }

            let isPlainSource = allowsAutomaticOnlineLyrics && !(connector is ServerLyricsConnector)
            resolvedPlainSource = isPlainSource

            let readLimit = LyricsSidecarTargetPolicy.maximumReadByteCount(for: song)
            guard let lyricsFile = try await authoritativeLyricsFile(
                for: song,
                connector: connector,
                maximumSize: readLimit
            ) else {
                if isPlainSource { return await automaticOnlineFallback(for: song) }
                return []
            }
            let cacheSnapshot = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id)
            let lyricsData = try await connector.fetchRange(
                path: lyricsFile.path,
                offset: 0,
                length: lyricsFile.size,
                priority: .background
            )
            guard !Task.isCancelled,
                  lyricsData.count == Int(lyricsFile.size) else { return [] }
            guard var parsed = await LyricsParser.decodeAndParseDocument(
                lyricsData,
                label: (lyricsFile.path as NSString).lastPathComponent,
                fileName: lyricsFile.fileName
            ) else {
                if isPlainSource { return await automaticOnlineFallback(for: song) }
                return []
            }
            guard !Task.isCancelled else { return [] }
            if !parsed.isEmpty {
                if let translation = lyricsFile.translation {
                    parsed = await mergingTranslationTrack(
                        into: parsed,
                        track: translation,
                        connector: connector,
                        maximumSize: readLimit
                    )
                    guard !Task.isCancelled else { return [] }
                }
                let persisted = await persistLoadedSourceLyrics(
                    parsed, forSongID: song.id, cachedDocument: cacheSnapshot
                )
                guard !Task.isCancelled else { return [] }
                guard persisted.didWrite else { return persisted.lines }
                logLoaded(parsed, song: song, tier: "Tier3")
                let displayed = parsed
                Task { @MainActor in
                    _ = await upgradeToTimingPreferredDocument(
                        for: song,
                        connector: connector,
                        displayed: displayed,
                        displayedFileName: lyricsFile.fileName,
                        documents: lyricsFile.documents,
                        baseName: lyricsFile.songBaseName
                    )
                }
                return parsed
            }
        } catch {
            guard !Task.isCancelled else { return [] }
            if let offline = await offlineCueAlbumLyrics(for: song, sourceManager: sourceManager) { return offline }
        }
        if resolvedPlainSource {
            return await automaticOnlineFallback(for: song)
        }
        plog("📜 LyricsLoader '\(song.title)' empty")
        return []
    }

    static func resolveAppleMusicLyrics(
        for song: Song,
        allowsAutomaticOnlineLyrics: Bool,
        store: MetadataAssetStore = .shared,
        fetchEmbedded: () async -> [LyricLine]?,
        fetchOnline: () async -> [LyricLine]?
    ) async -> [LyricLine] {
        guard !Task.isCancelled, await !store.hasUserClearedLyrics(forSongID: song.id) else { return [] }
        if let cached = await store.cachedLyrics(forSongID: song.id), !cached.isEmpty { return cached }
        let embedded = await fetchEmbedded()
        guard !Task.isCancelled, await !store.hasUserClearedLyrics(forSongID: song.id) else { return [] }
        if let embedded, !embedded.isEmpty {
            let wrote = await store.replaceLyricsIfUnchanged(
                embedded, forSongID: song.id, expectedFingerprint: nil, force: false, preservingSelection: true)
            guard !Task.isCancelled else { return [] }
            return wrote ? embedded : await store.cachedLyrics(forSongID: song.id) ?? []
        }
        // 媒体库读取可能排队，等待期间另一处加载或编辑已经写入。
        if let cached = await store.cachedLyrics(forSongID: song.id), !cached.isEmpty { return cached }
        guard allowsAutomaticOnlineLyrics, !Task.isCancelled else { return [] }
        let online = await fetchOnline()
        guard !Task.isCancelled, await !store.hasUserClearedLyrics(forSongID: song.id) else { return [] }
        return await store.cachedLyrics(forSongID: song.id) ?? online ?? []
    }

    /// 另一个加载器或编辑器已写入时，显示缓存中胜出的文档；写入被拒不代表没有歌词。
    static func persistLoadedSourceLyrics(
        _ lines: [LyricLine],
        forSongID songID: String,
        cachedDocument: [LyricLine]?
    ) async -> (lines: [LyricLine], didWrite: Bool) {
        let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
            lines,
            forSongID: songID,
            expectedFingerprint: cachedDocument.map(LyricsDocumentFingerprint.init(lines:)),
            force: false,
            origin: .sourceDocument
        )
        if wrote { return (lines, true) }
        return (await MetadataAssetStore.shared.cachedLyrics(forSongID: songID) ?? [], false)
    }

    /// 普通源确实没有歌词时的最后一站：Tier4 在线兜底，拿不到就按原样返回空。
    private static func automaticOnlineFallback(for song: Song) async -> [LyricLine] {
        if let embedded = await embeddedFallbackLyrics(for: song) {
            return embedded
        }
        // 标签是从同账号别的设备拿来的:那台设备读到过内嵌歌词,本机还没读过这个文件。
        // 在线歌词之前先读一次文件。
        if let peerLyrics = await AppServices.shared.metadataBackfill.readPendingPeerLyrics(for: song),
           !peerLyrics.isEmpty {
            guard !Task.isCancelled else { return [] }
            logLoaded(peerLyrics, song: song, tier: "Tier3b-peer-embedded")
            return peerLyrics
        }
        if let online = await automaticOnlineLyrics(for: song, expectedFingerprint: nil) {
            guard !Task.isCancelled else { return [] }
            logLoaded(online, song: song, tier: "Tier4-online")
            return online
        }
        plog("📜 LyricsLoader '\(song.title)' empty")
        return []
    }

    private static func scheduleAutomaticSourceRefresh(
        for song: Song,
        sourceType: MusicSourceType?,
        sourceManager: SourceManager,
        cachedDocument: [LyricLine]
    ) {
        guard LyricsAuthoritativeSourcePolicy.supportsServerDocument(sourceType) else { return }
        Task { @MainActor in
            _ = await refreshFromSource(
                for: song,
                sourceType: sourceType,
                sourceManager: sourceManager,
                cachedDocument: cachedDocument,
                trigger: .automatic
            )
        }
    }

    private static func scheduleSourceDocumentRecheck(
        for song: Song,
        sourceType: MusicSourceType?,
        sourceManager: SourceManager,
        cachedDocument: [LyricLine]
    ) {
        guard !LyricsAuthoritativeSourcePolicy.supportsServerDocument(sourceType) else { return }
        Task { @MainActor in
            _ = await recheckSourceDocument(
                for: song,
                sourceManager: sourceManager,
                cachedDocument: cachedDocument
            )
        }
    }

    /// 这次启动里已经核对过源里歌词文件的歌。没核对完的会移出去, 下次播放再核对。
    private static var sourceDocumentRecheckKeys: Set<String> = []

    /// 缓存命中后核对源里的歌词文件:
    /// - 缓存还不是逐字的: 读歌旁边当前那份歌词文件(几份并存时按时间轴精度自动挑),
    ///   按 `EmbeddedLyricsPrecedencePolicy.sourceDocumentReplaces(cached:with:link:)` 换掉缓存。
    ///   核对完按歌上的歌词引用记下, 引用不变就不再核对;
    /// - 歌旁边一份歌词文件都没有了, 而读标签时留着这首的内嵌歌词: 换回内嵌歌词(每次启动看一次)。
    /// 换了就通知各处歌词视图, 并把新歌词返回给调用方。
    static func recheckSourceDocument(
        for song: Song,
        sourceManager: SourceManager,
        cachedDocument: [LyricLine]
    ) async -> [LyricLine]? {
        if let choices = await MetadataAssetStore.shared.lyricsVersionPreferences(forSongID: song.id),
           choices.cleared || choices.selectedID != nil { return nil }
        guard await MetadataAssetStore.shared.lyricsSourceCollection(forSongID: song.id).selected == nil else { return nil }
        let cleared = await MetadataAssetStore.shared.hasUserClearedLyrics(forSongID: song.id)
        guard !cleared else { return nil }
        guard !song.isCueTrack,
              !song.isStreamDescriptor,
              !PodcastPlaybackSong.isEpisode(song),
              song.sourceID != AppleMusicLibraryIdentity.sourceID,
              !cachedDocument.isEmpty,
              cachedDocument.first?.documentIsLocalOverride != true else {
            return nil
        }
        let recheckKey = "\(song.sourceID)\u{1F}\(song.id)"
        guard !sourceDocumentRecheckKeys.contains(recheckKey) else { return nil }
        let embedded = await MetadataAssetStore.shared.embeddedFallbackLyrics(forSongID: song.id)
        let reference = song.lyricsFileName ?? ""
        let checkedReference = await MetadataAssetStore.shared.sourceRecheckReference(forSongID: song.id)
        let rechecksTiming = checkedReference != reference
            && EmbeddedLyricsPrecedencePolicy.shouldRecheckSourceDocument(cached: cachedDocument)
        let rechecksLRC = EmbeddedLyricsPrecedencePolicy.rechecksLRCCompanion(reference: reference, cached: cachedDocument)
        guard rechecksTiming || rechecksLRC || embedded != nil,
              sourceDocumentRecheckKeys.insert(recheckKey).inserted else { return nil }
        // 连不上、读到一半、缓存正被别处改写都不算核对过。
        var settled = false
        defer {
            if !settled { sourceDocumentRecheckKeys.remove(recheckKey) }
        }
        let cachedFingerprint = LyricsDocumentFingerprint(lines: cachedDocument)
        do {
            let connector = try await sourceManager.auxiliaryConnector(for: song)
            guard !(connector is ServerLyricsConnector) else {
                settled = true
                return nil
            }
            let replacement: [LyricLine]
            let forced: Bool
            let readLimit = LyricsSidecarTargetPolicy.maximumReadByteCount(for: song)
            if let lyricsFile = try await authoritativeLyricsFile(
                for: song,
                connector: connector,
                evaluatesTimingFirst: true,
                maximumSize: readLimit
            ) {
                // A previously checked LRC needs no second download when the directory
                // still has no companion and the cache contains only the original.
                guard rechecksTiming || (rechecksLRC && (lyricsFile.translation != nil
                    || cachedDocument.contains(where: { $0.manualTranslation?.source == .bilingualLRC }))) else {
                    settled = true
                    return nil
                }
                let data = try await connector.fetchRange(
                    path: lyricsFile.path,
                    offset: 0,
                    length: lyricsFile.size,
                    priority: .background
                )
                guard !Task.isCancelled,
                      data.count == Int(lyricsFile.size),
                      var parsed = await LyricsParser.decodeAndParseDocument(
                        data,
                        label: (lyricsFile.path as NSString).lastPathComponent,
                        fileName: lyricsFile.fileName
                      ),
                      !Task.isCancelled else { return nil }
                let link = EmbeddedLyricsPrecedencePolicy.sourceDocumentLink(
                    reference: song.lyricsFileName,
                    isPinned: LyricsDocumentPinStore.shared.pinnedFileName(forSongID: song.id) != nil
                )
                if let translation = lyricsFile.translation {
                    parsed = await mergingTranslationTrack(
                        into: parsed,
                        track: translation,
                        connector: connector,
                        maximumSize: readLimit
                    )
                }
                guard EmbeddedLyricsPrecedencePolicy.sourceDocumentReplaces(
                    cached: cachedDocument,
                    with: parsed,
                    link: link
                ) else {
                    await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                    settled = true
                    return nil
                }
                replacement = parsed
                forced = false
            } else {
                // 列过目录, 确实一份歌词文件都没有。
                await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                settled = true
                guard let embedded,
                      let preferred = await MetadataAssetStore.shared.preferredEmbeddedLyrics(forSongID: song.id, fallback: embedded),
                      MetadataAssetStore.lyricsFingerprint(preferred) != cachedFingerprint.rawValue else { return nil }
                // 歌词文件被删了: 缓存里是那份文件留下的, 不分时间轴粗细都换回内嵌歌词。
                replacement = preferred
                forced = true
            }
            guard !Task.isCancelled else { return nil }
            // 读的是歌旁边的歌词文件：按「从源读到的」写，用户保存过的那份只在源里真被别处改过时才换。
            // 文件被删后换回内嵌歌词不是读源，挡在用户保存的那份前面。
            let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
                replacement,
                forSongID: song.id,
                expectedFingerprint: cachedFingerprint,
                force: forced,
                preservingSelection: true,
                origin: forced ? .automatic : .sourceDocument
            )
            guard wrote else {
                // 缓存没被别处换掉却没写进去, 是有意留着的(用户自己写的译文等), 不必再核对。
                if await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id)
                    .map(LyricsDocumentFingerprint.init(lines:)) == cachedFingerprint {
                    await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
                    settled = true
                }
                return nil
            }
            if !forced {
                await MetadataAssetStore.shared.recordSourceRecheck(reference: reference, forSongID: song.id)
            }
            settled = true
            logLoaded(replacement, song: song, tier: forced ? "embedded-after-sidecar-removed" : "Tier3-recheck")
            NotificationCenter.default.post(name: .primuseLyricsDidChange, object: song.id)
            return replacement
        } catch {
            plog("📜 LyricsLoader '\(song.title)' sidecar recheck skipped: \(error.localizedDescription)")
            return nil
        }
    }

    /// 缓存里是读标签存下的内嵌歌词、文件里同一首歌的原文又不止一份时，按设置里现在那一档重挑
    /// （`EmbeddedLyricsVariantPriority`），改了设置不用重读文件。本机改过的、在歌词来源页选定过的、
    /// 在 App 里配过译文的不动。换了就写回缓存并返回新的那份。
    static func reselectedEmbeddedVariant(for song: Song, cached: [LyricLine]) async -> [LyricLine]? {
        await MetadataAssetStore.shared.reselectedEmbeddedLyrics(forSongID: song.id, cached: cached)
    }

    private static var embeddedRefreshRunning = false
    private static var embeddedRefreshPending = false

    /// Coalesce drag updates and finish each cache write before applying the latest preference.
    static func applyEmbeddedVariantPriorityChange() {
        embeddedRefreshPending = true
        guard !embeddedRefreshRunning else { return }
        embeddedRefreshRunning = true
        Task { @MainActor in
            defer { embeddedRefreshRunning = false }
            while embeddedRefreshPending {
                embeddedRefreshPending = false
                guard let song = AppServices.shared.playerService.currentSong,
                      let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id),
                      await reselectedEmbeddedVariant(for: song, cached: cached) != nil else { continue }
                NotificationCenter.default.post(name: .primuseLyricsDidChange, object: song.id)
            }
        }
    }

    /// 缓存里这份内嵌歌词是文件里的哪一份原文：只认整份文档（连同文件里的译文）规整后指纹完全相同的那份，
    /// 认不出就是 nil，不按文字猜。
    nonisolated static func embeddedVariant(
        matching cached: [LyricLine],
        in alternatives: EmbeddedLyricsAlternatives
    ) -> EmbeddedLyricsVariant? {
        let target = MetadataAssetStore.lyricsFingerprint(cached)
        return alternatives.variants.first { variant in
            embeddedDocument(for: variant, in: alternatives).map(MetadataAssetStore.lyricsFingerprint) == target
        }
    }

    /// 文件里的一份原文连同文件里的译文拼成的歌词，和读标签时选中它会得到的那份一样。
    nonisolated static func embeddedDocument(
        for variant: EmbeddedLyricsVariant,
        in alternatives: EmbeddedLyricsAlternatives
    ) -> [LyricLine]? {
        MetadataAssetStore.embeddedLyricsDocument(for: variant, in: alternatives)
    }

    /// 文件里的内嵌歌词: 读标签时存下的副本, 副本不在就现读一次文件(`EmbeddedLyricsProbe`)。
    /// 源里读不到歌词文件时先用它, 再去在线找; 用上了就写进缓存, 下次直接命中。
    static func embeddedFallbackLyrics(for song: Song) async -> [LyricLine]? {
        let store = MetadataAssetStore.shared
        guard await !store.hasUserClearedLyrics(forSongID: song.id) else { return nil }
        guard let fallback = await EmbeddedLyricsProbe.fallback(for: song),
              let embedded = await store.preferredEmbeddedLyrics(forSongID: song.id, fallback: fallback),
              !Task.isCancelled else { return nil }
        let wrote = await store.replaceLyricsIfUnchanged(
            embedded,
            forSongID: song.id,
            expectedFingerprint: nil,
            force: false
        )
        guard !Task.isCancelled else { return nil }
        let resolved = wrote
            ? embedded
            : await store.cachedLyrics(forSongID: song.id) ?? embedded
        logLoaded(resolved, song: song, tier: "embedded-fallback")
        return resolved
    }

    /// 同一首歌旁边有几份歌词文件、又没有人选定时, 每次启动比一次各份的时间轴精度,
    /// 把最细的那份记成自动选定(`LyricsDocumentPinStore.effectiveFileName`), 播放、
    /// 歌词来源页、编辑器与保存都按它读。这里自己列一次目录, 给不赶时间的调用方用。
    static func refreshAutomaticDocumentPick(
        for song: Song,
        connector: any MusicSourceConnector
    ) async {
        guard needsAutomaticDocumentPick(for: song, connector: connector),
              let target = try? await lyricsSidecarTarget(
                for: song,
                connector: connector,
                request: .catalog(pinned: nil)
              ) else { return }
        _ = await evaluateAutomaticDocumentPick(
            for: song,
            documents: target.documents,
            baseName: target.songBaseName,
            connector: connector
        )
    }

    /// 歌词已经按当前那份显示出来以后在后台比: 有时间轴更细的另一份就换上它,
    /// 写进缓存并通知各处歌词视图。已经是逐字的不比。`documents` 为 nil 时自己列目录。
    static func upgradeToTimingPreferredDocument(
        for song: Song,
        connector: any MusicSourceConnector,
        displayed: [LyricLine],
        displayedFileName: String? = nil,
        documents: [LyricsSidecarDocument]? = nil,
        baseName: String? = nil
    ) async -> [LyricLine]? {
        guard LyricsTimingLevel(lines: displayed) < .word,
              needsAutomaticDocumentPick(for: song, connector: connector) else { return nil }
        let listedDocuments: [LyricsSidecarDocument]
        let listedBaseName: String?
        if let documents {
            listedDocuments = documents
            listedBaseName = baseName
        } else {
            guard let target = try? await lyricsSidecarTarget(
                for: song,
                connector: connector,
                request: .catalog(pinned: nil)
            ) else { return nil }
            listedDocuments = target.documents
            listedBaseName = target.songBaseName
        }
        guard let pick = await evaluateAutomaticDocumentPick(
            for: song,
            documents: listedDocuments,
            baseName: listedBaseName,
            connector: connector
        ),
              displayedFileName.map({ pick.name.caseInsensitiveCompare($0) != .orderedSame }) ?? true,
              EmbeddedLyricsPrecedencePolicy.sourceDocumentReplaces(cached: displayed, with: pick.lines),
              !Task.isCancelled else { return nil }
        let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
            pick.lines,
            forSongID: song.id,
            expectedFingerprint: LyricsDocumentFingerprint(lines: displayed),
            force: false
        )
        guard wrote else { return nil }
        logLoaded(pick.lines, song: song, tier: "Tier3-timing-upgrade")
        NotificationCenter.default.post(name: .primuseLyricsDidChange, object: song.id)
        return pick.lines
    }

    private static func needsAutomaticDocumentPick(
        for song: Song,
        connector: any MusicSourceConnector
    ) -> Bool {
        let store = LyricsDocumentPinStore.shared
        return !song.isCueTrack
            && store.pinnedFileName(forSongID: song.id) == nil
            && !store.hasEvaluatedAutomaticPick(forSongID: song.id)
            && !(connector is ServerLyricsConnector)
    }

    /// 只有一份时不读任何文件就下结论; 几份并存才逐份读来比。选了别的就把那份的歌词
    /// 一起返回, 调用方不用再读一遍。
    private static func evaluateAutomaticDocumentPick(
        for song: Song,
        documents: [LyricsSidecarDocument],
        baseName: String?,
        connector: any MusicSourceConnector
    ) async -> (name: String, lines: [LyricLine])? {
        let store = LyricsDocumentPinStore.shared
        guard documents.count > 1 else {
            store.setAutomaticPick(nil, forSongID: song.id)
            return nil
        }
        var parsedDocuments: [[LyricLine]?] = []
        for (index, document) in documents.enumerated() {
            parsedDocuments.append(index < maximumComparedDocumentCount
                ? await readDocument(document, connector: connector)
                : nil)
        }
        let levels = parsedDocuments.map { $0.map(LyricsTimingLevel.init(lines:)) }
        // 一份都没读到(多半是网络), 这次不下结论, 下次再比。
        guard !Task.isCancelled, levels.contains(where: { $0 != nil }) else { return nil }
        let preferred = LyricsSidecarSelectionPolicy.timingPreferredDocument(
            baseName: baseName
                ?? ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension,
            names: documents.map(\.name),
            levels: levels
        )
        store.setAutomaticPick(preferred.map { documents[$0].name }, forSongID: song.id)
        guard let preferred, var lines = parsedDocuments[preferred] else { return nil }
        if let companion = documents[preferred].translation {
            lines = await mergingTranslationTrack(into: lines, track: companion, connector: connector)
        }
        plog("📜 LyricsLoader '\(song.title)' prefers \(documents[preferred].name) by timing")
        return (documents[preferred].name, lines)
    }

    private static let maximumComparedDocumentCount = 6

    private static func readDocument(
        _ document: LyricsSidecarDocument,
        connector: any MusicSourceConnector
    ) async -> [LyricLine]? {
        guard document.size > 0,
              document.size <= Int64(LyricsSidecarTargetPolicy.maximumContentByteCount),
              let data = try? await connector.fetchRange(
                path: document.path,
                offset: 0,
                length: document.size,
                priority: .background
              ),
              let text = LyricsParser.decodeText(data, label: document.name) else { return nil }
        let lines = LyricsParser.parseDocument(text, fileName: document.name)
        return lines.isEmpty ? nil : lines
    }

    private static func logLoaded(_ lines: [LyricLine], song: Song, tier: String) {
        let wordLevelCount = lines.filter { $0.isWordLevel }.count
        plog("📜 LyricsLoader '\(song.title)' \(tier) lines=\(lines.count) wordLevelLines=\(wordLevelCount) firstSyllables=\(lines.first?.syllables?.count ?? -1)")
    }

    /// Keep the downloaded album document available offline without caching it as a track's own lyrics.
    static func offlineCueAlbumLyrics(for song: Song, sourceManager: SourceManager) async -> [LyricLine]? {
        guard song.isCueTrack,
              !CueTrackLyricsSidecarPolicy.referencesTrackDocument(song.lyricsFileName, audioPath: song.filePath),
              let audio = sourceManager.cachedURL(for: song),
              let url = SidecarMetadataLoader.findLyrics(for: audio),
              let lines = SidecarMetadataLoader.loadLyrics(at: url), !lines.isEmpty,
              await !MetadataAssetStore.shared.isHiddenLyricsVersion(lines, forSongID: song.id) else { return nil }
        return lines
    }

    static func locallyMaterializedSourceText(
        for song: Song,
        sourceManager: SourceManager
    ) -> String? {
        guard !readsPinnedDocument(song),
              !song.isCueTrack,
              let cachedAudioURL = sourceManager.cachedURL(for: song),
              let lrcURL = SidecarMetadataLoader.findLyrics(for: cachedAudioURL),
              let data = try? Data(contentsOf: lrcURL),
              let text = LyricsParser.decodeText(data, label: lrcURL.lastPathComponent),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private static func normalizedEditableText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct AuthoritativeLyricsFile: Sendable {
        let path: String
        let size: Int64
        let translation: LyricsSidecarTranslation?
        let fileName: String
        /// 这次列目录看到的这首歌的全部歌词文件; 后台比时间轴时直接用, 不再列一次。
        let documents: [LyricsSidecarDocument]
        let songBaseName: String?
    }

    /// 歌词来源页标「使用中」的那份文件, 带列目录得到的实际大小。
    /// - Parameter evaluatesTimingFirst: 编辑器、后台核对这类不赶时间的读取先比完各份
    ///   歌词文件的时间轴再读; 播放不等, 先读当前那份, 比较放到后台。
    /// - Parameter maximumSize: 只读来显示时有声内容可以放宽(`maximumReadByteCount`);
    ///   编辑、写回核对用默认的 4 MB。
    static func authoritativeLyricsFile(
        for song: Song,
        connector: any MusicSourceConnector,
        evaluatesTimingFirst: Bool = false,
        maximumSize: Int = LyricsSidecarTargetPolicy.maximumContentByteCount
    ) async throws -> AuthoritativeLyricsFile? {
        if evaluatesTimingFirst {
            await refreshAutomaticDocumentPick(for: song, connector: connector)
        }
        let target: LyricsSidecarTarget
        do {
            target = try await lyricsSidecarTarget(for: song, connector: connector)
        } catch EmbeddedMetadataWritebackSourceError.conflict {
            // 两份可写文件、还没比过时间轴: 先读歌词来源页标「使用中」的那份, 不让播放空等。
            target = try await lyricsSidecarTarget(
                for: song,
                connector: connector,
                request: .catalog(for: song)
            )
        }
        guard target.exists, let existingPath = target.existingPath else { return nil }
        let translation = translationTrack(in: target)
        let maximumSize = Int64(maximumSize)
        if let size = target.existingSize, size > 0, size <= maximumSize {
            return AuthoritativeLyricsFile(
                path: existingPath,
                size: size,
                translation: translation,
                fileName: target.fileName,
                documents: target.documents,
                songBaseName: target.songBaseName
            )
        }
        let matches = try await connector.listFiles(at: target.containerPath).filter {
            !$0.isDirectory
                && $0.path == existingPath
                && $0.name.caseInsensitiveCompare(target.fileName) == .orderedSame
        }
        guard matches.count == 1,
              let item = matches.first,
              item.size > 0,
              item.size <= maximumSize else {
            throw EmbeddedMetadataWritebackSourceError.remoteVerificationFailed
        }
        return AuthoritativeLyricsFile(
            path: item.path,
            size: item.size,
            translation: translation,
            fileName: target.fileName,
            documents: target.documents,
            songBaseName: target.songBaseName
        )
    }

    static func lyricsSidecarTarget(
        for song: Song,
        connector: any MusicSourceConnector,
        request: LyricsDocumentRequest? = nil
    ) async throws -> LyricsSidecarTarget {
        let request = request ?? .current(for: song)
        if let resolver = connector as? any LyricsSidecarTargetResolving {
            return try await resolver.lyricsSidecarTarget(for: song, request: request)
        }
        return try await LyricsSidecarTargetPolicy.resolve(
            for: song,
            using: connector,
            request: request
        )
    }

    /// The file the listener picked on the lyric sources page, for a caller
    /// that otherwise fetches the scanner's remembered `lyricsFileName`. Nil
    /// for a song without a pin, or when the pinned file is gone and the
    /// default ranking took over — the caller's own path is right then.
    static func pinnedDocumentFile(
        for song: Song,
        connector: any MusicSourceConnector
    ) async throws -> (path: String, fileName: String)? {
        guard let pinned = LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id),
              !song.isCueTrack else { return nil }
        let target = try await lyricsSidecarTarget(for: song, connector: connector)
        guard target.exists,
              let path = target.existingPath,
              target.fileName.caseInsensitiveCompare(pinned) == .orderedSame else { return nil }
        return (path, target.fileName)
    }

    static func prefersCachedDocument(for song: Song) async -> Bool {
        if let choices = await MetadataAssetStore.shared.lyricsVersionPreferences(forSongID: song.id),
           choices.selectedID != nil { return true }
        if await MetadataAssetStore.shared.lyricsSourceCollection(forSongID: song.id).selected != nil { return true }
        guard let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) else { return false }
        let kind = LyricsDocumentSource.of(cached)?.kind
        return kind == .online || kind == .transcript
    }

    /// A song with a picked lyric file reads it from the source. The
    /// shortcuts that read a remembered cache file or the first same-name
    /// file next to a cached copy know nothing of the pick.
    nonisolated static func readsPinnedDocument(_ song: Song) -> Bool {
        !song.isCueTrack
            && LyricsDocumentPinStore.shared.effectiveFileName(forSongID: song.id) != nil
    }

    static func translationTrack(in target: LyricsSidecarTarget) -> LyricsSidecarTranslation? {
        guard let path = target.translationPath,
              let fileName = target.translationFileName,
              let size = target.translationSize else { return nil }
        return LyricsSidecarTranslation(path: path, fileName: fileName, size: size)
    }

    /// The companion track of the song's current document, for a caller that
    /// fetched that document by name and has no listing of its own. Resolving
    /// it costs a directory listing, so the caller decides first — by the
    /// document's own name — whether one can exist at all.
    static func translationTrack(
        for song: Song,
        primaryName: String,
        connector: any MusicSourceConnector
    ) async -> LyricsSidecarTranslation? {
        guard let target = try? await lyricsSidecarTarget(for: song, connector: connector, request: .named(primaryName)),
              target.exists, target.fileName.caseInsensitiveCompare(primaryName) == .orderedSame else { return nil }
        return translationTrack(in: target)
    }

    /// Attaches a translation track to the lines that were just parsed.
    /// A companion that is too large, unreachable or not the same timeline is
    /// simply not attached: the original track is the song's document either
    /// way.
    static func mergingTranslationTrack(
        into primary: [LyricLine],
        track: LyricsSidecarTranslation,
        connector: any MusicSourceConnector,
        maximumSize: Int = LyricsSidecarTargetPolicy.maximumContentByteCount
    ) async -> [LyricLine] {
        guard track.size > 0,
              track.size <= Int64(maximumSize) else {
            return primary
        }
        let data: Data
        do {
            data = try await connector.fetchRange(
                path: track.path,
                offset: 0,
                length: track.size,
                priority: .background
            )
        } catch {
            return primary
        }
        guard data.count == Int(track.size),
              let translation = await Task.detached(priority: .userInitiated, operation: {
                  LyricsParser.decodeText(data, label: track.fileName).map { LyricsParser.parse($0) }
              }).value,
              !translation.isEmpty else { return primary }
        return LyricsTranslationTrackPolicy.merging(
            primary: primary,
            translation: translation,
            companionFileName: track.fileName
        ) ?? primary
    }
}

// MARK: - Tier4: 普通源的自动在线歌词兜底

// 台账 `AutomaticOnlineLyricsLedger` 与开关门槛 `AutomaticOnlineLyricsGate` 在
// AutomaticOnlineLyricsLedger.swift,Apple TV 播放时的在线兜底共用同一份。

extension LyricsLoader {
    /// 在线歌词源按「标题+艺人」找歌词，有声内容的标题是「第 12 集」「Chapter 3」
    /// 这类章节名，搜到的只会是同名歌曲的歌词，和正在讲的内容毫无关系。所以有声
    /// 内容只认源里自带的（同目录 .lrc/.vtt/.srt、内嵌、服务端），自动在线查找
    /// 一律不走；用户在刮削页手动搜仍然可以。环境音(雨声、白噪音)没有歌词可找,同样不走。
    static func songAcceptsAutomaticOnlineLyrics(_ song: Song) -> Bool {
        SpokenWordStore.shared.isMusic(song)
    }

    /// 服务端源确认没有歌词后的在线兜底。播放页、锁屏、小组件、手表各自加载同一首歌,
    /// 以前每处各问一轮在线歌词源(没有歌词的歌半分钟里打四五轮); 现在同一首歌同时只问
    /// 一轮；成功后冷却 6 小时，未取到时 60 秒后允许再试。
    static func serverFallbackOnlineLyrics(
        for song: Song,
        settings: ScraperSettings? = nil,
        allowsAutomaticInternetRequests: Bool? = nil,
        fetchOnline: (@Sendable () async -> [LyricLine]?)? = nil
    ) async -> [LyricLine]? {
        guard !Task.isCancelled,
              await !MetadataAssetStore.shared.hasUserClearedLyrics(forSongID: song.id),
              AutomaticOnlineLyricsGate.allowsAutomaticFetch(settings: settings ?? ScraperSettings.load()) else { return nil }
        if let allowsAutomaticInternetRequests {
            guard allowsAutomaticInternetRequests else { return nil }
        } else {
            await NetworkMonitor.shared.waitForInitialPath()
            guard NetworkMonitor.shared.allowsAutomaticInternetRequests else { return nil }
        }
        let fetch: @Sendable () async -> [LyricLine]? = fetchOnline ?? {
            await AppServices.shared.scraperService.fetchOnlineLyrics(
                title: song.title, artist: song.artistName, album: song.albumTitle,
                duration: song.duration > 0 ? song.duration : nil
            )
        }
        return await AutomaticOnlineLyricsLedger.shared.serverFallbackLyrics(songID: song.id, fetch: fetch)
    }

    /// Tier4：本地/网盘等普通源确实没有歌词时，按启用顺序向在线歌词源取一次并写入缓存。
    /// 开关关、没有启用的歌词源、网络不通、台账说最近问过、任务被取消 → nil。
    static func automaticOnlineLyrics(
        for song: Song, expectedFingerprint: LyricsDocumentFingerprint?
    ) async -> [LyricLine]? {
        guard !Task.isCancelled, songAcceptsAutomaticOnlineLyrics(song),
              await !MetadataAssetStore.shared.hasUserClearedLyrics(forSongID: song.id),
              AutomaticOnlineLyricsGate.allowsAutomaticFetch(settings: ScraperSettings.load()) else { return nil }
        await NetworkMonitor.shared.waitForInitialPath()
        guard NetworkMonitor.shared.allowsAutomaticInternetRequests, !Task.isCancelled else { return nil }

        let ledger = AutomaticOnlineLyricsLedger.shared
        let fetch: @Sendable () async -> [LyricLine]? = {
            await AppServices.shared.scraperService.fetchOnlineLyrics(
                title: song.title, artist: song.artistName, album: song.albumTitle,
                duration: song.duration > 0 ? song.duration : nil
            )
        }
        if song.sourceID == AppleMusicLibraryIdentity.sourceID, expectedFingerprint == nil {
            return await ledger.appleMusicFallbackLyrics(songID: song.id, fetch: fetch)
        }
        guard let online = await ledger.serverFallbackLyrics(songID: song.id, fetch: fetch),
              !online.isEmpty, !Task.isCancelled else { return nil }
        let wrote = await MetadataAssetStore.shared.replaceLyricsIfUnchanged(
            online, forSongID: song.id, expectedFingerprint: expectedFingerprint, force: false
        )
        if wrote { return online }
        // 并发的编辑/刮削写入赢了：以最新缓存为准，不覆盖它。
        guard let latest = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id),
              !latest.isEmpty
        else { return nil }
        return latest
    }
}

extension MetadataAssetStore {
    /// Resolve the current and legacy cache references under the same preference as a fresh tag read.
    func cachedLyricsForPlayback(for song: Song) -> [LyricLine]? {
        guard !hasUserClearedLyrics(forSongID: song.id) else { return nil }
        let cached: [LyricLine]
        if let current = cachedLyrics(forSongID: song.id) {
            cached = current
        } else {
            guard !LyricsLoader.readsPinnedDocument(song),
                  let legacy = lyrics(named: song.lyricsFileName),
                  !isHiddenLyricsVersion(legacy, forSongID: song.id) else { return nil }
            if !replaceLyricsIfUnchanged(legacy, forSongID: song.id, expectedFingerprint: nil, force: false) {
                guard lyricsVersionPreferences(forSongID: song.id)?.permits(legacy) != false else { return nil }
                return cachedLyrics(forSongID: song.id) ?? legacy
            }
            cached = legacy
        }
        return reselectedEmbeddedLyrics(forSongID: song.id, cached: cached) ?? cached
    }

    func canReselectEmbeddedLyrics(_ cached: [LyricLine], alternatives: EmbeddedLyricsAlternatives, forSongID id: String) -> Bool {
        guard cached.first?.documentIsLocalOverride != true,
              !isUserPinned(forSongID: id),
              lyricsVersionPreferences(forSongID: id)?.selectedID == nil,
              lyricsSourceCollection(forSongID: id).selected == nil else { return false }
        if let source = LyricsDocumentSource.of(cached) {
            guard source.kind == .embedded else { return false }
        } else if LyricsLoader.embeddedVariant(matching: cached, in: alternatives) == nil {
            // Older caches have no source stamp. Only a complete match identifies an embedded version.
            return false
        }
        func hasLocalTranslation(_ line: LyricLine) -> Bool {
            line.allManualTranslations.contains { $0.source == .localEditor }
        }
        return !cached.contains { hasLocalTranslation($0) || $0.background?.contains(where: hasLocalTranslation) == true }
    }

    func preferredVariant(in alternatives: EmbeddedLyricsAlternatives) -> [LyricLine]? {
        guard let metadata = FileMetadataReader.Metadata.embeddedLyrics(from: alternatives, priority: .current()) else { return nil }
        return FileMetadataReader.parsedEmbeddedLyrics(from: metadata)
    }

    func reselectedEmbeddedLyrics(forSongID id: String, cached: [LyricLine]) -> [LyricLine]? {
        guard !Task.isCancelled,
              let alternatives = embeddedLyricsAlternatives(forSongID: id),
              canReselectEmbeddedLyrics(cached, alternatives: alternatives, forSongID: id),
              let preferred = preferredVariant(in: alternatives) else { return nil }
        let fingerprint = LyricsDocumentFingerprint(lines: cached)
        guard Self.lyricsFingerprint(preferred) != fingerprint.rawValue,
              replaceLyricsIfUnchanged(preferred, forSongID: id, expectedFingerprint: fingerprint,
                                       force: true, preservingSelection: true) else { return nil }
        return preferred
    }

    func preferredEmbeddedLyrics(forSongID id: String, fallback: [LyricLine]) -> [LyricLine]? {
        let preferred = embeddedLyricsAlternatives(forSongID: id).flatMap(preferredVariant) ?? fallback
        guard lyricsVersionPreferences(forSongID: id)?.permits(preferred) != false,
              !isHiddenLyricsVersion(preferred, forSongID: id) else { return nil }
        return preferred
    }
}
