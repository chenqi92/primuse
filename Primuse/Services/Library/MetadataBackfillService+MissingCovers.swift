import Foundation
import PrimuseKit

/// 封面文件不在本机了的歌(见 `MissingLocalCoverPolicy`):界面要显示它时把封面找回来。用户自己挑过的,先用另存着的那一份;
/// 其余的从这首歌自己的文件里读。离线副本和本机文件直接读;远端的和露面时补读封面同一套条件(不计流量、不省电、不发热),
/// 只读文件里放标签的那一小段。该不该读、轮到谁读、试过没成的由 `missingCovers.lane` 管着。
extension MetadataBackfillService {
    enum MissingCoverAnswer: Sendable {
        case found(Data)
        /// 试过没成,或者眼下不该读。
        case unavailable
        /// 曲库里没有这首歌,或者它记的已经不是这张封面。
        case notInLibrary
    }

    private enum MissingCoverRead: Sendable {
        case cover(EmbeddedCoverImage, from: StoredArtworkOrigin)
        /// 放标签的地方看全了,没有。
        case absent
        /// 没看全:图或标签大得一次读不完,或者只读得到文件开头。
        case incomplete
        case failed(String)
        /// 连接中途断了,或者连接器正好换掉了。
        case interrupted(String)
    }

    /// 用户挑过的那张封面缩小过的一份。
    private enum ChosenCoverCopy: Sendable {
        case found(EmbeddedCoverImage)
        /// 本机没有,iCloud 里也没有。
        case absent
        /// 这次没取成,或者眼下不该取:文件里也没找到时照它算,不能记成没有。
        case later(MissingCoverRecoveryLane.Outcome)
    }

    #if DEBUG
    /// 测试:不看这台机器的网络、电量和温度,远端的封面照读。
    static var readsMissingCoversInAnyConditionsForTesting = false
    #endif

    /// - Parameter isExplicit: 见 `MissingCoverRequest`。
    func recoverMissingCover(
        named reference: String, songID: String, sourceID: String?, isExplicit: Bool = false
    ) async -> MissingCoverAnswer {
        let lane = missingCovers.lane
        if !isExplicit, let sourceID,
           await lane.isPaused(sourceID: sourceID, conditions: Self.missingCoverConditions(sourceID: sourceID)) {
            return .unavailable
        }
        await readRowsAheadOffTheMain([songID])
        guard let song = library.storedSong(id: songID), song.coverArtFileName == reference else { return .notInLibrary }
        guard !library.disabledSourceIDs.contains(song.sourceID) else { return .unavailable }
        let plan = await artworkStore.planForMissingCover(reference, of: song, chosen: missingCovers.chosenCover(song.id))
        guard plan.replacement != .nothing else { return .unavailable }
        let localFile = await localFileForMissingCover(of: song)
        if localFile == nil, plan.livesOnlyInApp, isKnownToHoldNoCover(song) {
            giveUpMissingCover(named: reference, of: song)
            return .unavailable
        }
        let answer = await lane.recover(
            reference: reference, from: MissingCoverFile(song), hasWholeFile: localFile != nil,
            conditions: Self.missingCoverConditions(sourceID: song.sourceID), isExplicit: isExplicit
        ) { [weak self] in
            await self?.recoverCover(
                named: reference, of: song, plan: plan, localFile: localFile, isExplicit: isExplicit
            ) ?? .postponed
        }
        switch answer {
        case .found(let data):
            return .found(data)
        case .absent:
            // 用户自己挑的、分不清是不是他挑的,引用留着:摘掉之后会换成别的图。
            if plan.replacement == .anyCover { giveUpMissingCover(named: reference, of: song) }
            return .unavailable
        case .unavailable:
            return .unavailable
        }
    }

    /// 用户给这首歌换过封面,而它记的是更早的文件名,从名字上看不出来:引用一律留着,摘掉之后会换成文件里的那张。
    func keepsChosenCover(_ reference: String, of song: Song) -> Bool {
        StoredArtworkOrigin.resolve(reference) == nil && missingCovers.chosenCover(song.id) != nil
    }

    /// 没读成的,网络或者音乐源的设置变了就值得马上再试。
    private static func missingCoverConditions(sourceID: String) -> String {
        "\(NetworkMonitor.shared.pathGeneration)|\(CloudPlaybackSource.streamEpochTicket(sourceID: sourceID))"
    }

    /// 读标签时已经把这份文件看全了,里面没有封面。和别的设备同一张封面、在等同组那首读回来的不算。
    private func isKnownToHoldNoCover(_ song: Song) -> Bool {
        deferredArtworkState(for: song, hasCover: false) == .checkedNone && peerCoverKeyBySongID[song.id] == nil
    }

    // MARK: - 确认找不回来的

    /// 引用从这一行上摘掉,之后刮削和播放时自动补图才会管这首歌。以后露面不再为封面读这个文件,放这首歌时还会从缓存里再看一眼。
    /// 攒一小会儿一起写:滑过一长列时不为每一首各写一次曲库。
    private func giveUpMissingCover(named reference: String, of song: Song) {
        missingCovers.unrecoverable[song.id] = MusicLibrary.UnrecoverableCover(
            reference: reference, file: MissingCoverFile(song)
        )
        guard missingCovers.dropping == nil else { return }
        missingCovers.dropping = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            await self?.dropUnrecoverableCovers()
        }
    }

    private func dropUnrecoverableCovers() async {
        while !missingCovers.unrecoverable.isEmpty {
            // 「下载全部封面和歌词」一趟可能有成千上万首:分批写,两批之间让出主线程。
            let songIDs = Array(missingCovers.unrecoverable.keys.prefix(500))
            await readRowsAheadOffTheMain(songIDs)
            var covers: [String: MusicLibrary.UnrecoverableCover] = [:]
            for id in songIDs { covers[id] = missingCovers.unrecoverable.removeValue(forKey: id) }
            let songs = library.dropCovers(await artworkStore.stillUnreadable(covers))
            for song in songs {
                artworkGivenUpIDs.insert(song.id)
                noteArtworkMissDisposition(songID: song.id, awaitsPlayback: sourceDefersEmbeddedArtwork(song))
            }
            plog("🖼️ Missing cover: \(songs.count) songs let go of a cover that is not in their file either")
        }
        missingCovers.dropping = nil
    }

    // MARK: - 轮到这一首

    private func recoverCover(
        named reference: String, of song: Song, plan: MetadataAssetStore.MissingCoverPlan, localFile: URL?, isExplicit: Bool
    ) async -> MissingCoverRecoveryLane.Outcome {
        // 排队的时候,同一张图可能已经由别的歌补上了。
        if let data = await artworkStore.storedCover(named: reference) { return .recovered(data) }
        guard !isRereadingTags(songID: song.id) else { return .postponed }
        let started = Date()
        var pending: MissingCoverRecoveryLane.Outcome?
        if let contentID = plan.portableID {
            switch await chosenCoverCopy(contentID, isExplicit: isExplicit) {
            case .found(let cover):
                let outcome = await install(cover, from: .selected, named: reference, of: song, accepting: .anyCover)
                logMissingCover(of: song, since: started, "restored the picked one")
                return outcome
            case .later(let outcome):
                pending = outcome
            case .absent:
                break
            }
        }

        let read: MissingCoverRead
        if let localFile {
            guard !(await UbiquitousPlaybackFile.needsDownload(localFile)) else { return pending ?? .postponed }
            read = await readMissingCover(named: reference, of: song, at: localFile)
        } else {
            guard canReadMissingCoverFromSource(song), allowsMissingCoverTraffic(isExplicit: isExplicit) else {
                return pending ?? .postponed
            }
            read = await readMissingCoverFromSource(song)
        }

        let result: (outcome: MissingCoverRecoveryLane.Outcome, note: String)
        switch read {
        case .cover(let cover, let origin):
            if plan.replacement.accepts(cover) {
                let outcome = await install(cover, from: origin, named: reference, of: song, accepting: plan.replacement)
                result = (outcome, "found")
            } else {
                result = (pending ?? .absent, "another picture")
            }
        case .absent:
            result = (pending ?? .absent, "none in the file")
        case .incomplete:
            // 刮来的那张本来就不在文件里,没看全也不影响:它找不回来了。
            result = (pending ?? (plan.livesOnlyInApp ? .absent : .outOfReach), "not all of the tags within reach")
        case .failed(let reason):
            result = (.failed, reason)
        case .interrupted(let reason):
            if !Task.isCancelled {
                SourceArtworkFailureRetention.shared.recordInterruptedTransfer(sourceID: song.sourceID, reference: reference)
            }
            result = (.interrupted, reason)
        }
        logMissingCover(of: song, since: started, result.note)
        return result.outcome
    }

    private func logMissingCover(of song: Song, since started: Date, _ note: String) {
        guard !Task.isCancelled else { return }
        plog(String(format: "🖼️ Missing cover: read '%@' in %.2fs: %@", song.title, Date().timeIntervalSince(started), note))
    }

    private func install(
        _ cover: EmbeddedCoverImage, from origin: StoredArtworkOrigin, named reference: String, of song: Song,
        accepting replacement: MissingLocalCoverPolicy.Replacement
    ) async -> MissingCoverRecoveryLane.Outcome {
        let restoration = await library.restoreMissingCover(
            cover, from: origin, named: reference, for: song, accepting: replacement, store: artworkStore
        )
        switch restoration {
        case .restored: return .recovered(cover.data)
        case .replaced: return .replaced(cover.data)
        case .notStored: return .failed
        }
    }

    /// 本机存着就直接用;没有就向 iCloud 要这一张。
    private func chosenCoverCopy(_ contentID: String, isExplicit: Bool) async -> ChosenCoverCopy {
        if let cover = await artworkStore.portableCover(contentID: contentID) { return .found(cover) }
        guard allowsMissingCoverTraffic(isExplicit: isExplicit) else { return .later(.postponed) }
        let download = missingCovers.downloadChosenCover
        do {
            let cover = try await Self.withHardTimeout(seconds: 20) { () async throws -> EmbeddedCoverImage? in
                EmbeddedCoverImage(try await download(contentID))
            }
            guard let cover, cover.contentID == contentID else { return .absent }
            return .found(cover)
        } catch {
            plog("🖼️ Missing cover: iCloud copy \(contentID.prefix(8)) not fetched: \(error.localizedDescription)")
            return .later(Self.isInterruption(error) ? .interrupted : .failed)
        }
    }

    // MARK: - 从歌曲自己的文件里读

    private func localFileForMissingCover(of song: Song) async -> URL? {
        if let url = await sourceManager.cachedURLForBackgroundRead(for: song) { return url }
        return await sourceManager.directLocalFileURL(for: song)
    }

    /// 服务端曲库的封面由服务器给,不在内。
    private func canReadMissingCoverFromSource(_ song: Song) -> Bool {
        !song.isStreamDescriptor && !song.isDiscImageTrack
            && manuallyReadableSourceIDs().contains(song.sourceID)
            && !containerCodecOnlySourceIDs().contains(song.sourceID)
            && !directFileSourceIDs().contains(song.sourceID)
            && !sourceManager.isSourceOfflineOrUnreachable(song.sourceID)
    }

    private func allowsMissingCoverTraffic(isExplicit: Bool) -> Bool {
        #if DEBUG
        if Self.readsMissingCoversInAnyConditionsForTesting { return true }
        #endif
        return isExplicit || displayArtworkReadAllowed()
    }

    private func readMissingCoverFromSource(_ song: Song) async -> MissingCoverRead {
        // 别的格式要拿到整个文件才读得出封面。
        guard MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(song.fileFormat) else { return .incomplete }
        // 和露面时补读封面合用「同时读几首」的名额。
        displayArtworkReadingIDs.insert(song.id)
        defer { displayArtworkReadingIDs.remove(song.id) }
        let sourceManager = self.sourceManager
        let readsHeadOnly = rangeIgnoringSourceIDs.contains(song.sourceID)
        do {
            return try await Self.withHardTimeout(seconds: Self.perSongTimeout) { () async throws -> MissingCoverRead in
                let reader = try await sourceManager.metadataRangeReader(for: song)
                let search = try await ArtworkFetchService.searchEmbeddedCover(
                    for: song, upTo: MissingLocalCoverPolicy.maximumFetchedBytes
                ) { offset, length in
                    try Task.checkCancellation()
                    if readsHeadOnly, !WholeResourceMetadataRangePolicy.consumesWholeResponsePrefix(
                        requestedOffset: offset, requestedLength: length
                    ) {
                        throw MetadataRangeReadError.suffixRangeUnsupported
                    }
                    return try await SpeculativeRangeRead.withBoundedResponses(requestedLength: length) {
                        try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
                    }
                }
                switch search {
                case .found(let data):
                    guard let cover = EmbeddedCoverImage(data) else { return .absent }
                    return .cover(cover, from: .embedded)
                case .absent:
                    return .absent
                case .incomplete:
                    return .incomplete
                }
            }
        } catch {
            if Self.indicatesRangeUnsupported(error) {
                noteRangeIgnoringSource(song)
                return .incomplete
            }
            return Self.isInterruption(error)
                ? .interrupted(error.localizedDescription) : .failed(error.localizedDescription)
        }
    }

    /// 整个文件都在本机。当初用的是歌旁边的图片时先找那张。封面读不到、别的也一样读不到的(文件刚挪走、硬盘没接上),
    /// 不当成没有封面;损坏、被占用的文件可能一直读不回来,到点就放手。
    private func readMissingCover(named reference: String, of song: Song, at url: URL) async -> MissingCoverRead {
        do {
            return try await Self.withHardTimeout(seconds: Self.perSongTimeout) { () async throws -> MissingCoverRead in
                if StoredArtworkOrigin.resolve(reference) == .sidecar,
                   let image = SidecarMetadataLoader.findCoverArt(for: url, albumTitle: song.albumTitle),
                   let cover = EmbeddedCoverImage(try? Data(contentsOf: image)) {
                    return .cover(cover, from: .sidecar)
                }
                let data = try await ArtworkFetchService.embeddedAlbumCover(for: song, at: url)
                if let cover = EmbeddedCoverImage(data) { return .cover(cover, from: .embedded) }
                return await FileMetadataReader.read(from: url).hasTechnicalProperties ? .absent : .failed("unreadable file")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private nonisolated static func isInterruption(_ error: any Error) -> Bool {
        PlainHTTPClient.isInterruptedExchange(error) || OperationCancellationPolicy.isCancellation(error)
    }
}
