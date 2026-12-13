import Foundation
import PrimuseKit

/// 播放记录的内容判定(音乐、有声、播客、环境音)要看曲库里的那一行。几千条记录逐条按 id 点查目录:行缓存装不下,
/// 曲库里没有的歌(别的设备上播的)每次都要真去查,冷启动时在主线程上一条一句 SQL,要卡一两秒。
/// 这里先把一批记录里不同的歌按 id 一次读好,逐条判定时查读好的那一份;答案与逐条读的相同。判定依据变了要给整份记录
/// 重新判定时,这一批在主线程外读(`PlayHistoryStore.reclassifyEntries(with:)`),主线程上只逐条判定、套回。
extension PlayHistoryStore.Classification {
    /// 这首歌在曲库里的那一行:一批读好的里面有(含「读过、不在曲库里」)就用它,没读过的照旧按 id 读。
    func librarySong(id: String) -> Song? {
        if let resolved = resolvedSongs?[id] { return resolved }
        return try? library?.song(id: id)
    }

    /// 同一份判定,只是 `entries` 里的歌先按 id 一批读好(目录那一边几句 `IN` 查询,不是一首一句)。
    /// 一次至多物化 `LibraryScale.maxMaterializedRows` 首,更多的照旧逐条读;目录此刻答不了时原样返回
    /// (逐条读同样答不了,判定结果不变)。
    func resolvingSongs(for entries: [PlayHistoryStore.Entry]) -> Self {
        guard let lookup = library, !entries.isEmpty else { return self }
        let ids = Self.distinctSongIDs(in: entries)
        guard let songs = try? lookup.songs(ids: ids), songs.count == ids.count else { return self }
        var resolved = self
        resolved.resolvedSongs = Dictionary(uniqueKeysWithValues: zip(ids, songs))
        return resolved
    }

    /// 同 `resolvingSongs(for:)`(读的是同一批歌、答案相同),给主线程外那一轮用:一段一段地读。按 id 读走的是一条专用的
    /// 连接,主线程上按 id 读一首也排在它上面;一段只占它一两句查询的工夫,主线程上那一首不必等几千首读完。每段都比
    /// 行缓存的四分之一大,读回的行与一整批读时一样不进缓存。途中被取消(判定依据又变了)就不再读,原样返回。
    func resolvingSongsInSlices(for entries: [PlayHistoryStore.Entry], sliceSize: Int = 900) -> Self {
        guard let lookup = library, !entries.isEmpty else { return self }
        let ids = Self.distinctSongIDs(in: entries)
        var songs: [Song?] = []
        songs.reserveCapacity(ids.count)
        for slice in Self.readSlices(count: ids.count, size: sliceSize) {
            guard !Task.isCancelled, let part = try? lookup.songs(ids: Array(ids[slice])), part.count == slice.count else {
                return self
            }
            songs.append(contentsOf: part)
        }
        var resolved = self
        resolved.resolvedSongs = Dictionary(uniqueKeysWithValues: zip(ids, songs))
        return resolved
    }

    /// 一批记录里不同的歌,按第一次出现的先后,至多 `LibraryScale.maxMaterializedRows` 首。
    static func distinctSongIDs(in entries: [PlayHistoryStore.Entry]) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for entry in entries where seen.insert(entry.songID).inserted {
            ids.append(entry.songID)
            if ids.count == LibraryScale.maxMaterializedRows { break }
        }
        return ids
    }

    /// `count` 首分成连着的几段:一段一句查询那么多(`size`,默认 900 首),零头匀进各段,每段不少于 `size` 首
    /// (默认的比行缓存的四分之一大)、不到两倍;一共不到 `size` 首时就是一段。
    static func readSlices(count: Int, size: Int) -> [Swift.Range<Int>] {
        guard count > 0 else { return [] }
        let slices = max(1, count / max(1, size))
        return (0..<slices).map { index in
            (count * index / slices)..<(count * (index + 1) / slices)
        }
    }
}

extension PlayHistoryStore {
    /// 一轮判定在主线程外读好的那一份,连同开读那一刻判定依据(`classificationRevision`)与记录(`entriesMutation`)的记号。
    struct ClassificationPass: Sendable {
        let classificationRevision: Int
        let entriesMutation: UInt64
        let resolved: Classification
    }

    /// 判定依据变了(`refreshClassification`):按新的依据给记录重新判定、写进记录的内容。结果与当场一批读好再逐条判定的
    /// 相同,只是晚一点套上。记录里的歌在主线程外读,主线程上只做逐条判定和套回。同一时刻只有一轮在读:新的一轮先等
    /// 上一轮停下。读的途中记录变了(新的一次播放、远端并进来、清空、改 id)读好的这一份不套,照此刻的记录再读;判定依据
    /// 又变了就整份作废,由新的那一轮来套。没有目录可读、没有记录时不读目录,当场判定、套回(与原来一样)。
    func reclassifyEntries(with context: Classification) {
        let previous = classificationPass
        previous?.cancel()
        classificationPass = nil
        guard context.library != nil, !entries.isEmpty else {
            applyClassification(context)
            return
        }
        let revision = classificationRevision
        classificationPass = Task { [weak self] in
            await previous?.value
            while !Task.isCancelled {
                guard let self, self.classificationRevision == revision else { return }
                let pass = await self.readClassificationPass(context)
                guard !Task.isCancelled else { return }
                if self.applyClassificationPass(pass) {
                    self.classificationPass = nil
                    return
                }
            }
        }
    }

    /// 按此刻的记录读一份:记录里不同的歌在主线程外一批读好(`resolvingSongsInSlices(for:)`)。
    func readClassificationPass(_ context: Classification) async -> ClassificationPass {
        let snapshot = entries
        let revision = classificationRevision
        let mutation = entriesMutation
        let worker = Task.detached(priority: .utility) { context.resolvingSongsInSlices(for: snapshot) }
        let resolved = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        return ClassificationPass(classificationRevision: revision, entriesMutation: mutation, resolved: resolved)
    }

    /// 读好的那一份套回记录。读的途中判定依据或记录变了就不套,返回 false:过时的那一份不能盖掉刚改过的记录。
    @discardableResult
    func applyClassificationPass(_ pass: ClassificationPass) -> Bool {
        guard pass.classificationRevision == classificationRevision, pass.entriesMutation == entriesMutation else {
            return false
        }
        applyClassification(pass.resolved)
        return true
    }

    /// 逐条判定、套回记录:读好的歌直接查(不再读目录),有记录的内容没有证据的照旧(见 `Classification.enriching`)。
    private func applyClassification(_ resolved: Classification) {
        let enriched = entries.map(resolved.enriching)
        if enriched != entries {
            replaceEntries(enriched)
            scheduleSave()
            notifyChanged()
        }
        scheduleLegacyClassificationRecovery(resolved)
    }

    /// 等判定依据变了的那一轮套回记录(要等它落地的地方与测试用)。
    func waitForClassification() async {
        while let pass = classificationPass {
            await pass.value
            if classificationPass == pass { return }
        }
    }

    /// `musicEntries` 的主线程外版本:这一刻的记录与判定依据在主线程上取,逐条判定(含一批读歌)在后台做。
    func musicEntriesOffTheMain() async -> [Entry] {
        let snapshot = entries
        let context = classification
        return await Task.detached(priority: .userInitiated) {
            PlayHistoryStore.musicEntries(snapshot, classification: context)
        }.value
    }

    /// `topSongs(in:limit:)` 的主线程外版本,榜单相同:时间窗口内的记录与判定依据在主线程上取,
    /// 判定与排名(整理同一首歌的几份、按次数排)在后台做。首页智能推荐每次问服务之前都要这份榜。
    func topSongsOffTheMain(in range: Range, limit: Int = 20, now: Date = Date()) async -> [RankedItem] {
        let window = entries(in: range, now: now)
        let context = classification
        return await Task.detached(priority: .userInitiated) {
            PlayHistoryStore.rankedItems(
                from: PlayHistoryStore.musicEntries(window, classification: context), category: .songs, limit: limit
            )
        }.value
    }
}
