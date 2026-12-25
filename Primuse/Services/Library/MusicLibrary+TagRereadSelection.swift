import Foundation
import PrimuseKit

/// 「重新读取文件标签」挑好的歌和数好的数,确认框照它说。
struct TagRereadSelection: Sendable {
    let ids: ScrapeIDList
    let tally: LibraryTagRereadTally
}

extension MusicLibrary {
    /// 在主线程外把 `scope` 里能重新读标签的歌挑成名单:没几首的在内存里,多的直接写进 `journal` 旁边的 id 文件,
    /// 几十万首时手里也只有一页。`pending` 是这个源正在读的那一批里还没读到的,大批的不再挑它们;只有几首的照样挑,
    /// 它们会插在前面先读。nil:曲库此刻读不出来、名单写不下,或者取消了,不是「没有能读的」。
    func tagRereadSelection(
        in scope: LibraryTagRereadScope, sourceID: String, journal: TagRereadJournal, pending: [TagRereadFeed.Part] = []
    ) async -> TagRereadSelection? {
        guard let reader = readableCatalogReader else { return nil }
        // 在这台设备上移除了的歌,目录里可能还有它的行。
        let removed = deviceLocalExcludedSongIdentities
        var prefixes: [String: String] = [:]
        if !removed.isEmpty, let prefix = sourceIdentityResolver?(sourceID) { prefixes[sourceID] = prefix }
        let listed = await Self.tagRereadIDHashes(of: pending, beside: journal.listAnchor)
        do {
            return try await reader.readCancellable { [prefixes] catalog, cancellation -> TagRereadSelection in
                try journal.prepareDirectory()
                let few = TagRereadPolicy.immediateLimit
                let writer = ScrapeIDsWriter(beside: journal.listAnchor, inlineLimit: few)
                var first: [String] = []
                let tally = try catalog.tagRereads(
                    in: scope,
                    sourceID: sourceID,
                    isCancelled: { cancellation.isCancelled },
                    admits: { path in
                        removed.isEmpty || LibrarySongAdmissionPolicy.verdict(
                            sourceID: sourceID, filePath: path, prefixes: prefixes,
                            tombstones: [], deviceExclusions: removed
                        ) == .admitted
                    },
                    isListed: { id in
                        if first.count <= few { first.append(id) }
                        return listed.contains(id.hashValue)
                    },
                    take: { try writer.append($0) }
                )
                guard tally.readable + tally.alreadyListed > few else {
                    return TagRereadSelection(
                        ids: .memory(first),
                        tally: LibraryTagRereadTally(readable: first.count, withoutOwnTags: tally.withoutOwnTags)
                    )
                }
                return TagRereadSelection(ids: try writer.finish(), tally: tally)
            }
        } catch is CancellationError {
            return nil
        } catch {
            plog("Tag reread: the songs could not be listed source=\(sourceID.prefix(8)): \(error)")
            return nil
        }
    }

    /// 点名的歌(一张专辑、多选)按音乐源分开,各自的先后不变。只在主线程外查 id,全选几十万首也不把整首歌读出来。
    /// 曲库里没有的不在其中;nil:曲库此刻读不出来,或者取消了。
    func songIDsBySource(_ ids: [String]) async -> [(sourceID: String, ids: [String])]? {
        guard !ids.isEmpty else { return [] }
        guard let reader = readableCatalogReader else { return nil }
        do {
            return try await reader.readCancellable { catalog, cancellation -> [(sourceID: String, ids: [String])] in
                var order: [String] = []
                var split: [String: [String]] = [:]
                for start in stride(from: 0, to: ids.count, by: LibraryScale.maxMaterializedRows) {
                    if cancellation.isCancelled { throw CancellationError() }
                    let chunk = Array(ids[start..<min(ids.count, start + LibraryScale.maxMaterializedRows)])
                    let sources = try catalog.sourceIDs(forIDs: chunk)
                    for id in chunk {
                        guard let sourceID = sources[id] else { continue }
                        if split[sourceID] == nil { order.append(sourceID) }
                        split[sourceID, default: []].append(id)
                    }
                }
                return order.map { (sourceID: $0, ids: split[$0] ?? []) }
            }
        } catch is CancellationError {
            return nil
        } catch {
            plog("Tag reread: the selected songs could not be looked up count=\(ids.count): \(error)")
            return nil
        }
    }

    /// 还没读到的那些 id 只留散列:挑新名单时只问「在不在」,八十万首也就十几 MB,挑完就放掉。
    /// 哪一份读不出来就当没有它,最多是有几首读两遍。
    nonisolated private static func tagRereadIDHashes(
        of parts: [TagRereadFeed.Part], beside anchor: URL
    ) async -> Set<Int> {
        guard !parts.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) { () -> Set<Int> in
            var hashes = Set<Int>()
            for part in parts {
                for id in part.leftOver { hashes.insert(id.hashValue) }
                guard let file = part.file else { continue }
                var list = part.list
                if list == nil {
                    let opened = await ScrapeIDsFile.openOffTheMain(file, beside: anchor)
                    list = opened.map { ScrapeIDList.file($0) }
                }
                guard let list else { continue }
                var start = part.position
                while start < file.count {
                    let end = min(file.count, start + LibraryScale.maxMaterializedRows)
                    guard let ids = await list.ids(in: start..<end) else { break }
                    for id in ids { hashes.insert(id.hashValue) }
                    start = end
                }
            }
            return hashes
        }.value
    }
}
