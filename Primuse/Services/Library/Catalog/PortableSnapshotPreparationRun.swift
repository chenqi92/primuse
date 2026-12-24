import CryptoKit
import Foundation
import PrimuseKit

/// DL4 的整理(两遍加收尾),拆成能在页与页之间停下、存检查点、下次接着做的样子(DL7、DL8)。
///
/// 真机第 8 轮:5.5 万首的整理在一次后台时间(导出之后只剩 6–10 秒)里做不完,每一次都在整理里被收回、全扔掉。现在给它一个
/// 盘上的位置(`PortableSnapshotPreparationStore`)时,页与页之间问一句「停不停」(取消、剩下的时间放不下下一页),停就把做到
/// 哪(第几遍、读到哪、留下多少首、歌的字节写到多长、收到的封面与艺人)存进检查点;下次从检查点接着做。
/// DL8:两次退后台之间听歌、点喜欢、改歌单、写历史只改小状态,由 `FreshSmallState` 把此刻的小状态头换进去,新引用的歌按同一版
/// 歌曲库补查,封面没撞过预算墙就继续沿用,交出的字节与此刻整份重导重整理的逐字节相同。
/// 没有盘上位置时(iCloud 显式上传、Apple TV 直传)与 DL4 完全相同:页与页之间、第二遍每首歌之间看取消,取消就 nil,临时文件不留。
final class PortableSnapshotPreparationRun {
    /// 整理怎么结束的。
    enum Outcome: Sendable {
        /// 做完了;nil:放不下、读不了、写不进(与 DL4 相同,调用方当整理失败)。
        case finished(MusicLibrary.PortableSnapshotTransferData?)
        /// 停在页与页之间。`saved`:检查点存下了(false:存不下,下次从导出重来)。
        case stopped(reason: String, saved: Bool)
    }

    /// 下一步是什么(问「停不停」时带上本机量到的耗时)。
    enum NextUnit: Sendable {
        case page
        case finish
    }

    /// 按检查点整理时调用方给的:盘上位置、页与页之间的那一问、到点也存一份检查点的间隔。
    struct Resumable: Sendable {
        let store: PortableSnapshotPreparationStore
        /// 返回停下的理由;nil 接着做。
        let shouldStop: @Sendable (_ next: NextUnit, _ estimateMilliseconds: Int?) -> String?
        /// 做了这么久还没停也存一份(万一被系统收回之后进程没了,不至于全丢)。
        var checkpointInterval: Duration = .seconds(8)
        /// 把收尾拼出的整份写到这里(自动上传留着的快照),不再另写临时文件。
        let outputURL: URL
        /// 每做完一页叫一次:在后台时歇一会儿,别把处理器占满(REQ-498);nil 不歇。
        var restBetweenPages: (@Sendable () async -> Void)?
    }

    /// 自动上传在歌没变、只有小状态变了时给的新鲜小状态头(DL8)。
    struct FreshSmallState: Sendable {
        var headSnapshot: MusicLibrary.Snapshot
        var artworkOverridesDigest: String
        /// 按歌 id 查这一版曲库里的 `Song`(只查歌单与最近播放新添的那几首;nil 表示查不了,有新增引用时从导出重扫)。
        var lookupSongsByID: (@Sendable (Set<String>) -> [Song]?)?
    }

    /// 第一遍 / 第二遍开始时记下的歌词与封面缓存目录身份（浏览首页写 `REDIRECT:` 指针或放歌缓歌词不再打断整理；
    /// 上传完登记时记这一趟实际读过的目录版本,中途新落下的封面留给下一轮上传)。
    struct CapturedCacheIdentities: Codable, Equatable, Sendable {
        var lyricsDirectory: LibrarySnapshotSync.FileIdentity?
        var songArtworkDirectory: LibrarySnapshotSync.FileIdentity?
        var albumArtworkDirectory: LibrarySnapshotSync.FileIdentity?
        var artistArtworkDirectory: LibrarySnapshotSync.FileIdentity?
    }

    /// 整理完留给快照清单的元信息(DL8:之后小状态再变时,只要封面没撞预算墙且没走退路,直接换快照前面的小状态头)。
    struct FinishSummary: Codable, Equatable, Sendable {
        var retainedSourceIDs: [String]
        var artworkOverridesDigest: String
        var usedEncodedArtworkBytes: Int
        var hitArtworkBudgetLimit: Bool
        var usedFallbackRung: Bool
        var songArrayByteCount: Int
        var capturedCacheIdentities: CapturedCacheIdentities?
        /// 封面引用表带着歌选定的封面引用。以前整理的没有(解出来是 nil):不沿用它的封面,重新整理一次。
        var carriesChosenCovers: Bool? = nil
    }

    /// 这一次量到的(写进日志、存进本机的耗时表)。
    struct Timing: Sendable {
        var pageMillisecondsMax = 0
        var finishMilliseconds: Int?
        var checkpointMilliseconds: Int?
        var restoreMilliseconds: Int?
        /// 页与页之间一共歇了多少毫秒(不算进下面做了多少)。
        var restedMilliseconds = 0
        /// 这一次做了多少毫秒;加上之前各次的。
        var workMilliseconds = 0
        var totalWorkMilliseconds = 0
        var resumedFrom: (pass: Int, songs: Int)?
        var pass = 1
        var songsRead = 0
        var totalSongs: Int?
        var checkpointBytes = 0
    }

    private(set) var timing = Timing()
    private(set) var finishSummary: FinishSummary?

    private let data: Data
    private let reader: TopLevelJSONArrayReader
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private var snapshot: MusicLibrary.Snapshot
    private let cloudSources: [MusicSource]?
    private let hasCloudEligibleSources: Bool
    private let excludedSongSources: Set<String>?
    // crash-pattern: allow song-id-collection-property 歌单成员与最近播放引用到的歌(小状态,不随曲库),与 DL4 的局部变量相同
    private let referencedSongIDs: Set<String>
    // crash-pattern: allow song-id-collection-property 第一遍已经盯过的引用歌 id(小状态,上界同 referencedSongIDs)
    private var trackedReferencedSongIDs: Set<String>
    private var presentLyricsFileNames: Set<String>
    private var capturedCacheIdentities: CapturedCacheIdentities
    private let limits: MusicLibrary.PortableSnapshotSizeLimits
    private let pageSize: Int
    private let resumable: Resumable?
    private let freshSmallState: FreshSmallState?
    private let artworkOverridesDigest: String
    private let inputsDigest: String
    private var collector: PortableArtworkCollector
    private let collectorBudget: (raw: Int, encoded: Int)
    private let assetStore: MetadataAssetStore

    private var pass = 1
    private var position: TopLevelJSONArrayReader.Pages.Position?
    private var retainedCount = 0
    private var retainedSourceIDs = Set<String>()
    // crash-pattern: allow song-id-collection-property 引用到的歌里留下的(上界同 referencedSongIDs,小状态)
    private var retainedReferencedSongIDs = Set<String>()
    private var eligibleLyricsFileNames: Set<String>?
    private var totalSongs: Int?
    /// 第一遍编好的歌:没有盘上位置时是 DL4 的临时文件,有时是 `songs.part`。
    private var temporarySongOutput: LibraryCatalogExportOutput?
    private var durableSongOutput: ResumableSongBytesFile?
    private var persistedCovers: [String: PortableSnapshotPreparationStore.CoverFile] = [:]
    private var checkpointSequence = 0
    /// 这一次量过几页(没量过时不知道一页要多久:试一次)。
    private var pagesTimed = 0
    private var previousWorkMilliseconds = 0
    let startedAt = ContinuousClock.now
    private var lastCheckpoint = ContinuousClock.now

    /// 读头、算条件;读不了为 nil(与 DL4「解不出来就 nil」相同)。有盘上位置时接着那里的检查点(对不上就从头,并清掉)。
    init?(
        data: Data,
        cloudSources: [MusicSource]?,
        excludedSourceIDs: Set<String>,
        assetStore: MetadataAssetStore,
        maximumArtworkBytes: Int,
        limits: MusicLibrary.PortableSnapshotSizeLimits,
        pageSize: Int,
        resumable: Resumable?,
        freshSmallState: FreshSmallState? = nil
    ) {
        let decoder = Self.decoder()
        let encoder = Self.encoder()
        guard let reader = try? TopLevelJSONArrayReader(data: data, key: "songs"),
              let exportedSnapshot = try? decoder.decode(MusicLibrary.Snapshot.self, from: reader.objectWithEmptyArray()) else {
            return nil
        }
        let activeSnapshot: MusicLibrary.Snapshot
        let effectiveDataCount: Int
        if let freshSmallState {
            var cleanHead = freshSmallState.headSnapshot
            cleanHead.songs = []
            cleanHead.separateSongStore = nil
            guard let encodedHead = try? encoder.encode(cleanHead) else { return nil }
            activeSnapshot = cleanHead
            effectiveDataCount = encodedHead.count + max(0, reader.arrayRange.count - 2)
        } else {
            activeSnapshot = exportedSnapshot
            effectiveDataCount = data.count
        }
        self.data = data
        self.reader = reader
        self.decoder = decoder
        self.encoder = encoder
        self.snapshot = activeSnapshot
        self.cloudSources = cloudSources
        self.limits = limits
        self.pageSize = max(1, pageSize)
        self.resumable = resumable
        self.freshSmallState = freshSmallState
        self.assetStore = assetStore
        let overridesDigest = freshSmallState?.artworkOverridesDigest
            ?? Self.artworkOverridesDigest(activeSnapshot.artworkOverrides, encoder: encoder)
        self.artworkOverridesDigest = overridesDigest
        // 没有云端源列表时什么都不过滤(局域网),也就不是「只剩本机源」的那种曲库。
        hasCloudEligibleSources = cloudSources?.contains(where: MusicSourceCloudSyncPolicy.isEligible) ?? true
        // 这台设备单独关了 iCloud 同步的源:扫描结果也不出设备。
        excludedSongSources = cloudSources.map {
            MusicSourceCloudSyncPolicy.deviceLocalSourceIDs(in: $0).union(excludedSourceIDs)
        }
        // 歌单成员与最近播放引用到的歌(小状态,不随曲库):过滤之后只需要知道其中哪些留下了。
        let referenced = Self.referencedSongIDs(in: activeSnapshot, filteringForCloud: cloudSources != nil)
        referencedSongIDs = referenced
        trackedReferencedSongIDs = referenced
        eligibleLyricsFileNames = cloudSources == nil ? nil : []
        // 歌词名单只记歌词目录里此刻有的文件:上传随后就从这个目录按名单挑,名单之外的文件本来就不传。
        presentLyricsFileNames = cloudSources == nil ? [] : autoreleasepool {
            Set((try? FileManager.default.contentsOfDirectory(atPath: MetadataAssetStore.shared.lyricsDirectoryURL.path)) ?? [])
        }
        capturedCacheIdentities = Self.currentCacheIdentities(assetStore: assetStore)
        let availableEncodedBytes = max(0, limits.encodedBytes - effectiveDataCount - 512)
        let maximumRawArtworkBytes = min(max(0, maximumArtworkBytes), availableEncodedBytes * 3 / 4)
        collectorBudget = (maximumRawArtworkBytes, availableEncodedBytes)
        let freshCollector = PortableArtworkCollector(
            assetStore: assetStore, maximumRawBytes: maximumRawArtworkBytes, maximumEncodedBytes: availableEncodedBytes
        )
        collector = freshCollector
        inputsDigest = resumable == nil ? "" : Self.digest(
            cloudSources: cloudSources, excludedSourceIDs: excludedSourceIDs, maximumArtworkBytes: maximumArtworkBytes,
            limits: limits, pageSize: max(1, pageSize), configuration: freshCollector.artistConfiguration,
            unknownArtist: freshCollector.unknownArtistName,
            songArrayByteCount: reader.arrayRange.count, artworkOverridesDigest: overridesDigest
        )
        if let resumable {
            collector.stopsWhenCancelled = false
            if !restore(from: resumable.store) {
                guard (try? resumable.store.reset()) != nil,
                      let output = try? ResumableSongBytesFile(url: resumable.store.songBytesURL, resumingAt: 0) else { return nil }
                durableSongOutput = output
                collector.includeUploadedCovers(activeSnapshot.artworkOverrides)
            }
        } else {
            collector.includeUploadedCovers(activeSnapshot.artworkOverrides)
            temporarySongOutput = LibraryCatalogExportOutput(head: Data())
        }
    }

    /// 建一个整理、做到停下或做完,交回结果与这一次量到的(主线程上的调用方用:整理本身在主线程外做)。读不了为 nil。
    nonisolated static func prepare(
        data: Data, cloudSources: [MusicSource]?, excludedSourceIDs: Set<String>, assetStore: MetadataAssetStore,
        maximumArtworkBytes: Int, limits: MusicLibrary.PortableSnapshotSizeLimits, pageSize: Int, resumable: Resumable?,
        freshSmallState: FreshSmallState? = nil
    ) async -> (outcome: Outcome, timing: Timing)? {
        guard let run = PortableSnapshotPreparationRun(
            data: data, cloudSources: cloudSources, excludedSourceIDs: excludedSourceIDs, assetStore: assetStore,
            maximumArtworkBytes: maximumArtworkBytes, limits: limits, pageSize: pageSize, resumable: resumable,
            freshSmallState: freshSmallState
        ) else { return nil }
        let outcome = await run.run()
        return (outcome, run.timing)
    }

    private var identity: String {
        (resumable?.store.exportIdentity ?? "") + "|" + inputsDigest
    }

    // MARK: - Running

    func run() async -> Outcome {
        let outcome = await runPasses()
        timing.workMilliseconds = max(0, Self.milliseconds(since: startedAt) - timing.restedMilliseconds)
        timing.totalWorkMilliseconds = previousWorkMilliseconds + timing.workMilliseconds
        return outcome
    }

    private func runPasses() async -> Outcome {
        while true {
            switch pass {
            case 1:
                if let stop = await firstPass() { return stop }
            case 2:
                if let stop = await secondPass() { return stop }
            default:
                return await finish()
            }
        }
    }

    /// 第一遍:过滤,记下整库的结论,留下的歌编码写进文件(只编这一次)。nil:这一遍做完了。
    private func firstPass() async -> Outcome? {
        // 歌的字节已经超过最宽的上限时,前面接什么都放不下:不必编完。
        let largestLimit = max(limits.encodedBytes, limits.withoutArtworkBytes)
        guard var pages = makePages() else { return .finished(nil) }
        while true {
            if let stop = stopBeforeUnit(.page, position: pages.position) { return stop }
            let pageStarted = ContinuousClock.now
            let outcome: Bool? = autoreleasepool {
                switch Self.nextSongPage(&pages, decoder: decoder, pass: 1) {
                case .unreadable: return nil
                case .end: return false
                case .songs(let songs):
                    let retained = songs.filter(keeps)
                    for song in retained {
                        retainedSourceIDs.insert(song.sourceID)
                        if referencedSongIDs.contains(song.id) { retainedReferencedSongIDs.insert(song.id) }
                        if eligibleLyricsFileNames != nil, !presentLyricsFileNames.isEmpty {
                            let expectedName = MetadataAssetStore.shared.expectedLyricsFileName(for: song.id)
                            if presentLyricsFileNames.contains(expectedName) { eligibleLyricsFileNames?.insert(expectedName) }
                            if let legacyName = song.lyricsFileName, LyricsSnapshotEncoder.isValidFileName(legacyName),
                               presentLyricsFileNames.contains(legacyName) {
                                eligibleLyricsFileNames?.insert(legacyName)
                            }
                        }
                        collector.includeSelectedCover(of: song)
                        collector.noteArtists(of: song)
                    }
                    guard !retained.isEmpty else { return true }
                    guard let batch = try? encoder.encode(retained), batch.count >= 2 else { return nil }
                    if retainedCount > 0 { appendSongBytes(Data([UInt8(ascii: ",")])) }
                    appendSongBytes(batch[(batch.startIndex + 1)..<(batch.endIndex - 1)])
                    retainedCount += retained.count
                    return true
                }
            }
            switch outcome {
            case nil:
                return .finished(nil)
            case false?:
                totalSongs = pages.elementCount
                timing.totalSongs = pages.elementCount
                let pass2Caches = Self.currentCacheIdentities(assetStore: assetStore)
                capturedCacheIdentities.songArtworkDirectory = pass2Caches.songArtworkDirectory
                capturedCacheIdentities.albumArtworkDirectory = pass2Caches.albumArtworkDirectory
                capturedCacheIdentities.artistArtworkDirectory = pass2Caches.artistArtworkDirectory
                pass = 2
                position = nil
                return nil
            case true?:
                notePage(started: pageStarted, pages: pages)
                if songBytesCount > largestLimit {
                    plog("☁️ portable snapshot too large while encoding songs bytes>\(songBytesCount) songs>=\(retainedCount)")
                    return .finished(nil)
                }
                position = pages.position
                if let failed = periodicCheckpoint() { return failed }
                await restBetweenPages()
            }
        }
    }

    /// 第二遍:用户选的封面都定下之后,按歌的顺序收专辑封面与歌的封面。nil:这一遍做完了。
    private func secondPass() async -> Outcome? {
        guard var pages = makePages() else { return .finished(nil) }
        while true {
            if resumable == nil {
                guard !Task.isCancelled else { return .finished(nil) }
            } else if let stop = stopBeforeUnit(.page, position: pages.position) {
                return stop
            }
            let pageStarted = ContinuousClock.now
            switch Self.nextSongPage(&pages, decoder: decoder, pass: 2) {
            case .unreadable:
                return .finished(nil)
            case .end:
                pass = 3
                position = nil
                return nil
            case .songs(let songs):
                for song in songs where keeps(song) {
                    guard await collector.includeCachedCovers(of: song) else { return .finished(nil) }
                }
                notePage(started: pageStarted, pages: pages)
                position = pages.position
                if let failed = periodicCheckpoint() { return failed }
                await restBetweenPages()
            }
        }
    }

    /// 收尾:艺人封面,小状态按留下的歌过滤,四级退路拼出整份。
    private func finish() async -> Outcome {
        if resumable != nil, let stop = stopBeforeUnit(.finish, position: nil) { return stop }
        let finishStarted = ContinuousClock.now
        defer { timing.finishMilliseconds = Self.milliseconds(since: finishStarted) }
        guard await collector.includeArtistCovers() else { return .finished(nil) }
        let songBytes: Data
        do {
            // 一首都没留下(只有本机源的曲库):空的,不去映射一个空文件。
            songBytes = try finishedSongBytes()
        } catch {
            plog("☁️ portable snapshot preparation could not keep the encoded songs: \(error)")
            return .finished(nil)
        }
        Self.filterSmallState(
            &snapshot, filteringForCloud: cloudSources != nil,
            retainedSourceIDs: retainedSourceIDs, retainedReferencedSongIDs: retainedReferencedSongIDs
        )
        // 封面的几张表交给快照之后,收集器与这里的局部量都不再拿着它们:只留字节数(`transfer` 要用),
        // 不然整理的最后一步里同一批封面(几十 MB)会被收集器多留到这个整理对象放掉。
        let artworkRawBytes: Int
        do {
            let artwork = collector.collection
            snapshot.artworkAssets = artwork.customAssets.isEmpty ? nil : artwork.customAssets
            snapshot.cachedArtworkAssets = artwork.cachedAssets.isEmpty ? nil : artwork.cachedAssets
            snapshot.artworkCacheReferences = artwork.references.isEmpty ? nil : artwork.references
            snapshot.coverContentSongIDs = artwork.coverContentSongIDs.isEmpty ? nil : artwork.coverContentSongIDs
            artworkRawBytes = artwork.rawBytes
        }
        collector.releaseCollectedArtwork()

        // 四级退路:每一级只换前面的小状态,歌的字节不变,整份大小 = 小状态(歌为空时)+ 歌的字节。
        var outputFailed = false
        func output(limit: Int) -> Data? {
            guard !outputFailed,
                  let headPrefix = Self.encodeHeadPrefix(snapshot, songBytesCount: songBytes.count, limit: limit, encoder: encoder) else {
                return nil
            }
            // 头的字节已经有了,后面的退路只会再去掉封面,不会再读这四张表:这里就放掉,别带着它们去拼整份。
            snapshot.artworkAssets = nil
            snapshot.cachedArtworkAssets = nil
            snapshot.artworkCacheReferences = nil
            snapshot.coverContentSongIDs = nil
            do {
                return try assemble(head: headPrefix, songBytes: songBytes)
            } catch {
                plog("☁️ portable snapshot preparation could not write the prepared snapshot: \(error)")
                outputFailed = true
                return nil
            }
        }
        func transfer(_ data: Data, artworkBytes: Int, usedFallbackRung: Bool) -> MusicLibrary.PortableSnapshotTransferData {
            finishSummary = FinishSummary(
                retainedSourceIDs: retainedSourceIDs.sorted(),
                artworkOverridesDigest: artworkOverridesDigest,
                usedEncodedArtworkBytes: collector.currentUsedEncodedBytes,
                hitArtworkBudgetLimit: collector.didHitBudgetLimit,
                usedFallbackRung: usedFallbackRung,
                songArrayByteCount: reader.arrayRange.count,
                capturedCacheIdentities: capturedCacheIdentities,
                carriesChosenCovers: true
            )
            return MusicLibrary.PortableSnapshotTransferData(
                data: data,
                eligibleLyricsFileNames: eligibleLyricsFileNames,
                eligibleSongCount: retainedCount,
                artworkBytes: artworkBytes,
                hasCloudEligibleSources: hasCloudEligibleSources
            )
        }
        if let data = output(limit: limits.encodedBytes) {
            return .finished(transfer(data, artworkBytes: artworkRawBytes, usedFallbackRung: false))
        }

        // 放不下时先丢封面内容表:它只是让别的设备少读几次文件,Apple TV 看得见的
        // 封面更要紧。
        let coverContentSongIDs = snapshot.coverContentSongIDs
        if coverContentSongIDs != nil {
            snapshot.coverContentSongIDs = nil
            if let data = output(limit: limits.encodedBytes) {
                return .finished(transfer(data, artworkBytes: artworkRawBytes, usedFallbackRung: true))
            }
        }

        // Artwork is optional. Never fall back to the unfiltered raw snapshot
        // for CloudKit, because that would reintroduce device-local songs.
        snapshot.artworkAssets = nil
        snapshot.cachedArtworkAssets = nil
        snapshot.artworkCacheReferences = nil
        if let coverContentSongIDs {
            snapshot.coverContentSongIDs = coverContentSongIDs
            if let data = output(limit: limits.encodedBytes) {
                return .finished(transfer(data, artworkBytes: 0, usedFallbackRung: true))
            }
            snapshot.coverContentSongIDs = nil
        }
        guard let data = output(limit: limits.withoutArtworkBytes) else { return .finished(nil) }
        return .finished(transfer(data, artworkBytes: 0, usedFallbackRung: true))
    }

    private func keeps(_ song: Song) -> Bool {
        excludedSongSources?.contains(song.sourceID) != true
    }

    private func makePages() -> TopLevelJSONArrayReader.Pages? {
        guard let position else { return reader.pages(maximumCount: pageSize) }
        return reader.pages(maximumCount: pageSize, resumingAt: position)
    }

    private var songBytesCount: Int { durableSongOutput?.count ?? temporarySongOutput?.count ?? 0 }

    private func appendSongBytes(_ bytes: Data) {
        if let durableSongOutput {
            durableSongOutput.append(bytes)
        } else {
            temporarySongOutput?.append(bytes)
        }
    }

    private func finishedSongBytes() throws -> Data {
        guard retainedCount > 0 else { return Data() }
        if let durableSongOutput {
            try durableSongOutput.close()
            self.durableSongOutput = nil
            guard let store = resumable?.store else { return Data() }
            return try Data(contentsOf: store.songBytesURL, options: .alwaysMapped)
        }
        return try temporarySongOutput?.finish() ?? Data()
    }

    /// 拼出交出去的那一份:小状态(去掉末尾 `]}`)+ 歌 + `]}`。有盘上位置时直接写进留着的快照文件。
    private func assemble(head: Data, songBytes: Data) throws -> Data {
        guard let url = resumable?.outputURL else {
            let assembled = LibraryCatalogExportOutput(head: head)
            assembled.append(songBytes)
            assembled.append(contentsOf: Array("]}".utf8))
            return try assembled.finish()
        }
        return try Self.writeAssembledFile(head: head, songBytes: songBytes, to: url)
    }

    // MARK: - Stopping and checkpoints

    /// 页与页之间(以及收尾之前)问一次停不停;停就存检查点。
    private func stopBeforeUnit(_ next: NextUnit, position: TopLevelJSONArrayReader.Pages.Position?) -> Outcome? {
        guard let resumable else {
            return Task.isCancelled ? .finished(nil) : nil
        }
        let estimate: Int?
        switch next {
        case .page: estimate = pagesTimed > 0 ? max(1, timing.pageMillisecondsMax) : nil
        case .finish: estimate = nil
        }
        guard let reason = resumable.shouldStop(next, estimate.map { $0 + (timing.checkpointMilliseconds ?? 0) }) else {
            return nil
        }
        self.position = position
        return .stopped(reason: reason, saved: saveCheckpoint())
    }

    private func notePage(started: ContinuousClock.Instant, pages: TopLevelJSONArrayReader.Pages) {
        pagesTimed += 1
        timing.pageMillisecondsMax = max(timing.pageMillisecondsMax, Self.milliseconds(since: started))
        timing.pass = pass
        timing.songsRead = pages.elementCount
        timing.totalSongs = totalSongs
    }

    /// 做了 `checkpointInterval` 还没停也存一份。存不下就当整理失败(下次从导出重来),不带着存不下的盘接着做。
    private func periodicCheckpoint() -> Outcome? {
        guard let resumable, ContinuousClock.now - lastCheckpoint >= resumable.checkpointInterval else { return nil }
        return saveCheckpoint() ? nil : .finished(nil)
    }

    /// 歇着的时间不算在检查点的间隔里,不会因为歇得久就多写几份。
    private func restBetweenPages() async {
        guard let rest = resumable?.restBetweenPages else { return }
        let restStarted = ContinuousClock.now
        await rest()
        let rested = ContinuousClock.now - restStarted
        lastCheckpoint = lastCheckpoint.advanced(by: rested)
        timing.restedMilliseconds += Int(rested / .milliseconds(1))
    }

    /// 存下此刻的状态(总在页与页之间)。成功为 true。
    @discardableResult
    func saveCheckpoint() -> Bool {
        guard let store = resumable?.store else { return false }
        let saveStarted = ContinuousClock.now
        defer {
            lastCheckpoint = .now
            timing.checkpointMilliseconds = Self.milliseconds(since: saveStarted)
        }
        do {
            try durableSongOutput?.check()
            let state = collector.checkpoint
            var covers: [PortableSnapshotPreparationStore.CoverFile] = []
            for (kind, assets) in [(false, state.assets), (true, state.cachedAssets)] {
                for (id, bytes) in assets {
                    if let file = persistedCovers[(kind ? "c:" : "u:") + id] {
                        covers.append(file)
                        continue
                    }
                    let file = try store.writeCover(id: id, data: bytes, cached: kind, index: persistedCovers.count)
                    persistedCovers[(kind ? "c:" : "u:") + id] = file
                    covers.append(file)
                }
            }
            checkpointSequence += 1
            let writer = try store.makeStateWriter(sequence: checkpointSequence)
            writer.strings(retainedSourceIDs)
            writer.strings(retainedReferencedSongIDs)
            writer.strings(trackedReferencedSongIDs)
            writer.bool(eligibleLyricsFileNames != nil)
            writer.strings(eligibleLyricsFileNames ?? [])
            writer.strings(presentLyricsFileNames)
            writer.int(collectorBudget.raw)
            writer.int(collectorBudget.encoded)
            writer.int(state.usedBytes)
            writer.int(state.usedEncodedBytes)
            writer.bool(state.artworkBudgetExhausted)
            writer.bool(state.hitBudgetLimit)
            writer.dictionary(state.references)
            writer.int(state.coverContentSongIDs.count)
            for (key, songIDs) in state.coverContentSongIDs {
                writer.string(key)
                writer.strings(songIDs)
            }
            writer.dictionary(state.preparedContent)
            writer.strings(state.attemptedContent)
            writer.data(state.visitedFiles.encodedKeys)
            writer.strings(state.visitedFiles.otherNames)
            writer.dictionary(state.artists.firstNameByID)
            writer.dictionary(state.artists.thumbnailByID)
            let written = try writer.finish()
            timing.workMilliseconds = max(0, Self.milliseconds(since: startedAt) - timing.restedMilliseconds)
            timing.totalWorkMilliseconds = previousWorkMilliseconds + timing.workMilliseconds
            try store.commit(PortableSnapshotPreparationStore.Header(
                identity: identity, pass: pass,
                position: position ?? TopLevelJSONArrayReader.Pages.Position(cursor: reader.arrayRange.lowerBound + 1, elementCount: 0),
                retainedCount: retainedCount, songBytes: songBytesCount, totalSongs: totalSongs,
                stateFile: writer.url.lastPathComponent, stateBytes: written.bytes, stateSHA256: written.sha256,
                covers: covers, capturedCacheIdentities: capturedCacheIdentities,
                workMilliseconds: timing.totalWorkMilliseconds, savedAt: Date()
            ))
            timing.checkpointBytes = store.diskBytes
            return true
        } catch {
            plog("☁️ portable snapshot preparation could not save its checkpoint: \(error)")
            return false
        }
    }

    /// 接着盘上的检查点做;对不上(或没有)为 false。
    private func restore(from store: PortableSnapshotPreparationStore) -> Bool {
        let restoreStarted = ContinuousClock.now
        guard store.hasCheckpoint else { return false }
        guard let (header, state) = store.loadHeader(identity: identity),
              header.pass >= 1, header.pass <= 3,
              header.pass == 1 || header.position.elementCount == 0 || header.totalSongs != nil,
              reader.pages(maximumCount: pageSize, resumingAt: header.position) != nil,
              let covers = store.loadCovers(header.covers) else {
            plog("☁️ portable snapshot preparation: the checkpoint does not match this export; preparing from the start")
            return false
        }
        do {
            var records = CheckpointRecordReader(state)
            let sourceIDs = try records.strings()
            let referenced = try records.strings()
            let trackedReferenced = try records.strings()
            let hasLyrics = try records.bool()
            let lyrics = try records.strings()
            let savedPresentLyrics = try records.strings()
            let savedMaxRaw = try records.int()
            let savedMaxEncoded = try records.int()
            let usedBytes = try records.int()
            let usedEncodedBytes = try records.int()
            let exhausted = try records.bool()
            let hitBudgetLimit = try records.bool()
            let references = try records.dictionary()
            var coverContentSongIDs: [String: [String]] = [:]
            let contentKeys = try records.int()
            for _ in 0..<max(0, contentKeys) {
                let key = try records.string()
                coverContentSongIDs[key] = try records.strings()
            }
            let prepared = try records.dictionary()
            let attempted = try records.strings()
            let visitedKeys = try records.data()
            let visitedOthers = try records.strings()
            let firstNames = try records.dictionary()
            let thumbnails = try records.dictionary()
            guard records.isAtEnd,
                  let visited = PortableCoverFileNameSet(encodedKeys: visitedKeys, otherNames: visitedOthers) else { return false }
            let budgetCompatible = (savedMaxRaw == collectorBudget.raw && savedMaxEncoded == collectorBudget.encoded)
                || (!hitBudgetLimit && !exhausted && usedBytes <= collectorBudget.raw && usedEncodedBytes <= collectorBudget.encoded)
            guard budgetCompatible else {
                plog("☁️ portable snapshot preparation: artwork budget moved after hitting the limit; preparing from the start")
                return false
            }
            let savedTracked = Set(trackedReferenced)
            let newlyReferenced = referencedSongIDs.subtracting(savedTracked)
            var resolvedRetainedReferenced = Set(referenced).intersection(referencedSongIDs)
            if !newlyReferenced.isEmpty, !(header.pass == 1 && header.position.elementCount == 0) {
                guard let lookup = freshSmallState?.lookupSongsByID,
                      let songs = lookup(newlyReferenced) else {
                    plog("☁️ portable snapshot preparation: newly referenced songs require scanning from the start")
                    return false
                }
                for song in songs where keeps(song) && newlyReferenced.contains(song.id) {
                    resolvedRetainedReferenced.insert(song.id)
                }
            }
            let output = try ResumableSongBytesFile(url: store.songBytesURL, resumingAt: header.songBytes)
            let restoredCollector = PortableArtworkCollector(
                assetStore: assetStore, maximumRawBytes: collectorBudget.raw, maximumEncodedBytes: collectorBudget.encoded,
                restoring: .init(
                    usedBytes: usedBytes, usedEncodedBytes: usedEncodedBytes, artworkBudgetExhausted: exhausted,
                    hitBudgetLimit: hitBudgetLimit,
                    assets: covers.custom, cachedAssets: covers.cached, references: references,
                    coverContentSongIDs: coverContentSongIDs, preparedContent: prepared, attemptedContent: Set(attempted),
                    visitedFiles: visited, artists: .init(firstNameByID: firstNames, thumbnailByID: thumbnails)
                )
            )
            restoredCollector.stopsWhenCancelled = false
            collector = restoredCollector
            durableSongOutput = output
            pass = header.pass
            position = header.position.elementCount == 0 ? nil : header.position
            retainedCount = header.retainedCount
            totalSongs = header.totalSongs
            retainedSourceIDs = Set(sourceIDs)
            retainedReferencedSongIDs = resolvedRetainedReferenced
            trackedReferencedSongIDs = savedTracked.union(referencedSongIDs)
            let currentPresentLyrics = presentLyricsFileNames
            presentLyricsFileNames = Set(savedPresentLyrics).intersection(currentPresentLyrics)
            eligibleLyricsFileNames = hasLyrics ? Set(lyrics).intersection(currentPresentLyrics) : nil
            if let savedCaches = header.capturedCacheIdentities {
                capturedCacheIdentities = savedCaches
            }
            previousWorkMilliseconds = header.workMilliseconds
            for file in header.covers { persistedCovers[(file.cached ? "c:" : "u:") + file.id] = file }
            checkpointSequence = Int(header.stateFile.dropFirst("state-".count).dropLast(".bin".count)) ?? 0
            timing.restoreMilliseconds = Self.milliseconds(since: restoreStarted)
            timing.resumedFrom = (header.pass, header.position.elementCount)
            timing.pass = header.pass
            timing.songsRead = header.position.elementCount
            timing.totalSongs = header.totalSongs
            return true
        } catch {
            plog("☁️ portable snapshot preparation: the checkpoint is unreadable (\(error)); preparing from the start")
            return false
        }
    }

    // MARK: - Small-state head splicing for kept snapshots (DL8)

    /// 整理好的 `payload.json` 已经躺在盘上,之后用户听歌、点喜欢、改歌单只动了小状态(DL8):
    /// 只要封面没撞过预算墙、上次没走退路、自定义封面覆盖表也没变,就把新鲜的小状态头过滤后接在原来的歌字节前面,
    /// 不重跑那几十秒的两遍整理,交出的字节与此刻整份重导重整理的逐字节相同;接不上返回 nil(调用方重新整理)。
    static func spliceFreshSmallStateOntoPreparedPayload(
        at payloadURL: URL,
        summary: FinishSummary,
        artworkBytes: Int,
        freshSmallState: FreshSmallState,
        cloudSources: [MusicSource]?,
        excludedSourceIDs: Set<String>,
        maximumArtworkBytes: Int,
        limits: MusicLibrary.PortableSnapshotSizeLimits = .standard
    ) -> Data? {
        guard !summary.hitArtworkBudgetLimit, !summary.usedFallbackRung, summary.carriesChosenCovers == true,
              summary.artworkOverridesDigest == freshSmallState.artworkOverridesDigest,
              let existingData = try? Data(contentsOf: payloadURL, options: .alwaysMapped),
              let reader = try? TopLevelJSONArrayReader(data: existingData, key: "songs") else {
            return nil
        }
        let decoder = Self.decoder()
        let encoder = Self.encoder()
        guard let oldHead = try? decoder.decode(MusicLibrary.Snapshot.self, from: reader.objectWithEmptyArray()) else {
            return nil
        }
        var cleanHead = freshSmallState.headSnapshot
        cleanHead.songs = []
        cleanHead.separateSongStore = nil
        guard let encodedRawFreshHead = try? encoder.encode(cleanHead) else { return nil }
        let effectiveExportCount = encodedRawFreshHead.count + max(0, summary.songArrayByteCount - 2)
        let availableEncodedBytes = max(0, limits.encodedBytes - effectiveExportCount - 512)
        let maximumRawArtworkBytes = min(max(0, maximumArtworkBytes), availableEncodedBytes * 3 / 4)
        guard artworkBytes <= maximumRawArtworkBytes, summary.usedEncodedArtworkBytes <= availableEncodedBytes else {
            return nil
        }

        let excludedSources = cloudSources.map {
            MusicSourceCloudSyncPolicy.deviceLocalSourceIDs(in: $0).union(excludedSourceIDs)
        }
        let referenced = Self.referencedSongIDs(in: cleanHead, filteringForCloud: cloudSources != nil)
        var retainedReferenced = Set<String>()
        if !referenced.isEmpty {
            guard let lookup = freshSmallState.lookupSongsByID,
                  let found = lookup(referenced) else { return nil }
            for song in found where excludedSources?.contains(song.sourceID) != true && referenced.contains(song.id) {
                retainedReferenced.insert(song.id)
            }
        }
        Self.filterSmallState(
            &cleanHead, filteringForCloud: cloudSources != nil,
            retainedSourceIDs: Set(summary.retainedSourceIDs), retainedReferencedSongIDs: retainedReferenced
        )
        cleanHead.artworkAssets = oldHead.artworkAssets
        cleanHead.cachedArtworkAssets = oldHead.cachedArtworkAssets
        cleanHead.artworkCacheReferences = oldHead.artworkCacheReferences
        cleanHead.coverContentSongIDs = oldHead.coverContentSongIDs

        let songSlice = existingData[(reader.arrayRange.lowerBound + 1)..<(reader.arrayRange.upperBound - 1)]
        guard let headPrefix = Self.encodeHeadPrefix(
            cleanHead, songBytesCount: songSlice.count, limit: limits.encodedBytes, encoder: encoder
        ) else {
            return nil
        }
        let temporaryURL = payloadURL.deletingLastPathComponent().appendingPathComponent("payload-spliced.tmp")
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard (try? Self.writeAssembledFile(head: headPrefix, songBytes: songSlice, to: temporaryURL)) != nil else {
            return nil
        }
        do {
            _ = try FileManager.default.replaceItemAt(payloadURL, withItemAt: temporaryURL)
            return try Data(contentsOf: payloadURL, options: .alwaysMapped)
        } catch {
            return nil
        }
    }

    // MARK: - Helpers

    static func referencedSongIDs(in snapshot: MusicLibrary.Snapshot, filteringForCloud: Bool) -> Set<String> {
        guard filteringForCloud else { return [] }
        var referenced = Set<String>()
        for members in (snapshot.playlistSongIDs ?? [:]).values { referenced.formUnion(members) }
        referenced.formUnion(snapshot.recentPlaybackSongIDs ?? [])
        return referenced
    }

    static func filterSmallState(
        _ snapshot: inout MusicLibrary.Snapshot,
        filteringForCloud: Bool,
        retainedSourceIDs: Set<String>,
        retainedReferencedSongIDs: Set<String>
    ) {
        guard filteringForCloud else { return }
        snapshot.automaticArtistArtworkCatalogs?.removeAll {
            !retainedSourceIDs.contains($0.sourceID)
        }
        if var playlistSongIDs = snapshot.playlistSongIDs {
            for playlistID in playlistSongIDs.keys {
                playlistSongIDs[playlistID]?.removeAll {
                    !retainedReferencedSongIDs.contains($0) && !PlaylistPendingEntry.isPendingID($0)
                }
            }
            snapshot.playlistSongIDs = playlistSongIDs
        }
        snapshot.recentPlaybackSongIDs?.removeAll {
            !retainedReferencedSongIDs.contains($0)
        }
    }

    static func encodeHeadPrefix(
        _ head: MusicLibrary.Snapshot, songBytesCount: Int, limit: Int, encoder: JSONEncoder
    ) -> Data? {
        // 头带着整库的封面(Base64,几十 MB):编码的临时对象在这里放掉,末尾两个字节就地去掉,不再整份拷一遍。
        guard var encodedHead = autoreleasepool(invoking: { try? encoder.encode(head) }),
              encodedHead.count + songBytesCount <= limit else { return nil }
        let suffix = Data("\"songs\":[]}".utf8)
        guard encodedHead.count > suffix.count, encodedHead.suffix(suffix.count).elementsEqual(suffix),
              [UInt8(ascii: "{"), UInt8(ascii: ",")].contains(encodedHead[encodedHead.endIndex - suffix.count - 1]) else {
            plog("☁️ portable snapshot preparation: the snapshot head no longer ends with the songs array")
            return nil
        }
        encodedHead.removeLast(2)
        return encodedHead
    }

    static func writeAssembledFile(head: Data, songBytes: Data, to url: URL) throws -> Data {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: head)
        try handle.write(contentsOf: songBytes)
        try handle.write(contentsOf: Data("]}".utf8))
        try handle.close()
        return try Data(contentsOf: url, options: .alwaysMapped)
    }

    static func artworkOverridesDigest(_ overrides: [LibraryArtworkOverride]?, encoder: JSONEncoder) -> String {
        let data = (try? encoder.encode(overrides ?? [])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func currentCacheIdentities(assetStore: MetadataAssetStore) -> CapturedCacheIdentities {
        CapturedCacheIdentities(
            lyricsDirectory: LibrarySnapshotSync.fileIdentity(at: MetadataAssetStore.shared.lyricsDirectoryURL),
            songArtworkDirectory: LibrarySnapshotSync.fileIdentity(at: assetStore.artworkContentDirectoryURL),
            albumArtworkDirectory: LibrarySnapshotSync.fileIdentity(
                at: assetStore.artworkDirectoryURL.appendingPathComponent("album")
            ),
            artistArtworkDirectory: LibrarySnapshotSync.fileIdentity(
                at: assetStore.artworkDirectoryURL.appendingPathComponent("artist")
            )
        )
    }

    static func sourceFilterDigest(cloudSources: [MusicSource]?, excludedSourceIDs: Set<String>) -> String {
        guard let cloudSources else { return "lan" }
        let hasEligible = cloudSources.contains(where: MusicSourceCloudSyncPolicy.isEligible)
        let excluded = MusicSourceCloudSyncPolicy.deviceLocalSourceIDs(in: cloudSources)
            .union(excludedSourceIDs)
            .sorted()
            .joined(separator: "\u{1E}")
        return "cloud:\(hasEligible ? 1 : 0):\(excluded)"
    }

    /// 整理条件的摘要（按歌数组的字节长度、实际影响快照过滤的源集合与自定义封面覆盖表摘要算，
    /// 不把被动歌词目录名录或源连接探测时间戳算进来，让听歌、浏览首页和网络探测不再作废检查点）。
    /// `rules`:收封面的规则是第几版,规则一变就换。v6:原样发出的封面不再另带引用,选定的文件必须指到名字里那张原图。
    /// v5 每张都带,更早的都没有;接着那样的检查点做,前后两截规则不同,所以从头整理。
    static func digest(
        rules: String = "v6",
        cloudSources: [MusicSource]?, excludedSourceIDs: Set<String>, maximumArtworkBytes: Int,
        limits: MusicLibrary.PortableSnapshotSizeLimits, pageSize: Int, configuration: ArtistNameConfiguration,
        unknownArtist: String, songArrayByteCount: Int, artworkOverridesDigest: String
    ) -> String {
        var hasher = SHA256()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        func add(_ text: String) { hasher.update(data: Data((text + "\u{1F}").utf8)) }
        add(rules)
        add(Self.sourceFilterDigest(cloudSources: cloudSources, excludedSourceIDs: excludedSourceIDs))
        add("\(maximumArtworkBytes) \(limits.encodedBytes) \(limits.withoutArtworkBytes) \(pageSize) \(songArrayByteCount)")
        add(artworkOverridesDigest)
        add((try? encoder.encode(configuration)).map { String(decoding: $0, as: UTF8.self) } ?? "?")
        add(unknownArtist)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    enum SongPage {
        case songs([Song])
        case end
        case unreadable
    }

    /// 解出下一页歌;解码时留下的自动释放对象在这一页之内就放掉。
    static func nextSongPage(_ pages: inout TopLevelJSONArrayReader.Pages, decoder: JSONDecoder, pass: Int) -> SongPage {
        let page: SongPage = autoreleasepool {
            do {
                guard let data = try pages.next() else { return .end }
                return .songs(try decoder.decode([Song].self, from: data))
            } catch {
                plog("☁️ portable snapshot page unreadable after \(pages.elementCount) songs: \(error)")
                return .unreadable
            }
        }
        #if DEBUG
        if case .songs = page { PortableSnapshotPreparationTesting.pageDidDecode?(pass, pages.elementCount) }
        #endif
        return page
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }
}
