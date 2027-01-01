import Darwin
import Foundation
import PrimuseKit

extension SourceManager {
    /// Seeds head/tail bytes fetched during a cold-start pre-playback probe
    /// (M4A/MP4/ALAC container profile or WAV payload check) into the song's
    /// sparse `.partial` prewarm cache so `CloudPlaybackSource` reuses them
    /// immediately without re-downloading `[0..256 KiB)` or the tail.
    func seedColdStartProbeBytes(
        song: Song,
        head: Data,
        tail: Data,
        fileSize: Int64
    ) async {
        guard automaticAudioCachingEnabled,
              fileSize > 0,
              !song.isStreamDescriptor,
              song.sourceID != AudioPlayerService.dlnaSourceID,
              audioCacheReadsAreAllowed(for: song.sourceID),
              cachedURL(for: song) == nil else {
            return
        }
        let existing = await existingPrewarmSeed(for: song)
        let bestHead: Data
        if let existingHead = existing?.head, existingHead.count >= head.count {
            bestHead = existingHead
        } else {
            bestHead = head
        }
        guard !bestHead.isEmpty else { return }

        let bestTail: Data
        if let existingTail = existing?.tail, existingTail.count >= tail.count {
            bestTail = existingTail
        } else {
            bestTail = tail
        }
        let existingHeadCount = existing?.head.count ?? 0
        let existingTailCount = existing?.tail.count ?? 0
        guard bestHead.count > existingHeadCount || bestTail.count > existingTailCount else {
            return
        }
        await seedPrewarmCache(song: song, head: bestHead, tail: bestTail, fileSize: fileSize)
    }
}

// MARK: - Reading a seed

extension CloudPlaybackSource.PrewarmMarker {
    /// Tests: runs with the sparse file open, before its marker is read.
    nonisolated(unsafe) static var seedOpenedForTesting: (@Sendable (URL) -> Void)?

    /// Opens the sparse file at `partial` together with the ranges its marker
    /// vouches for, or returns nil.
    ///
    /// Another seed can replace both at any time. Replacing removes the old
    /// marker, swaps the file and only then places the new marker, so a marker
    /// read while the opened file is still the one at `partial` belongs to it.
    /// Ranges cannot tell files apart (a later seed may restore the same ones);
    /// file numbers can, because an open file keeps its number from being reused.
    static func openSeed(partial: URL) -> (handle: FileHandle, ranges: [Range<Int64>], size: Int64)? {
        guard let handle = try? FileHandle(forReadingFrom: partial) else { return nil }
        seedOpenedForTesting?(partial)
        let marker = URL(fileURLWithPath: partial.path + CloudPlaybackSource.prewarmMarkerSuffix)
        var opened = stat()
        var current = stat()
        guard let ranges = read(from: marker)?.swiftRanges, let end = ranges.map(\.upperBound).max(),
              fstat(handle.fileDescriptor, &opened) == 0, stat(partial.path, &current) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino,
              Int64(opened.st_size) >= end else {
            try? handle.close()
            return nil
        }
        return (handle, ranges, Int64(opened.st_size))
    }
}

// MARK: - Growing a seed

extension SourceManager {
    /// Whether the seed on disk already holds what queue prefetch would keep
    /// for `song`: the head and, for an MP4 whose index follows its audio,
    /// that index. A seed from a library sweep or a cancelled prefetch can
    /// have the whole head and only the usual short tail.
    func upcomingSeedIsComplete(for song: Song, minimumHeadBytes: Int64) async -> Bool {
        guard isPrewarmed(song: song, minimumHeadBytes: minimumHeadBytes) else { return false }
        let fileSize = song.fileSize
        guard fileSize > 0 else { return true }
        let partial = URL(fileURLWithPath: cacheURL(for: song).path + ".partial")
        return await Task.detached(priority: .utility) {
            guard let seed = CloudPlaybackSource.PrewarmMarker.openSeed(partial: partial) else { return true }
            defer { try? seed.handle.close() }
            // Only box headers are needed, and those in front of the audio of
            // such a file are small.
            guard let start = try? seed.handle.read(upToCount: 64 * 1024),
                  let head = seed.ranges.first else { return true }
            let tail = UpcomingPlaybackPrefetchPolicy.seedTailByteCount(
                defaultTail: 0,
                headByteCount: head.upperBound,
                layout: AudioPayloadLayout.locate(head: start, fileSize: fileSize),
                fileSize: fileSize
            )
            guard tail > 0 else { return true }
            return CloudPlaybackSource.uncachedWriteRanges(
                requested: (fileSize - tail)..<fileSize,
                cachedRanges: seed.ranges
            ).isEmpty
        }.value
    }

    /// Whether writing a seed of this size would add nothing to the one on disk.
    func storedSeedCovers(song: Song, headCount: Int64, tailCount: Int64, fileSize: Int64) -> Bool {
        guard isPrewarmed(song: song, minimumHeadBytes: max(Self.prewarmHeadSize, headCount)) else { return false }
        let tailStart = max(headCount, fileSize - tailCount)
        let marker = URL(fileURLWithPath: cacheURL(for: song).path + ".partial" + CloudPlaybackSource.prewarmMarkerSuffix)
        guard tailStart < fileSize,
              let stored = CloudPlaybackSource.PrewarmMarker.read(from: marker)?.swiftRanges else { return true }
        return CloudPlaybackSource.uncachedWriteRanges(
            requested: tailStart..<fileSize, cachedRanges: stored
        ).isEmpty
    }

    struct PrewarmSeedWork: Sendable {
        /// Names the staging files: two seeds of one song never share them.
        let id = UUID()
        let partial: URL
        let marker: URL
        let head: Data
        let tail: Data
        let fileSize: Int64

        /// 种子先写到暂存路径, 确认没有会话认领目标路径之后才改名发布。
        /// 这样写盘的那一段时间里活跃会话的 `.partial` 完全不受影响。
        var stagedPartial: URL { URL(fileURLWithPath: "\(partial.path).\(id.uuidString)\(Self.stageSuffix)") }
        var stagedMarker: URL { URL(fileURLWithPath: "\(marker.path).\(id.uuidString)\(Self.stageSuffix)") }

        static let stageSuffix = ".seedstage"
    }

    /// The seed on disk, told apart from one published later in its place.
    struct PublishedPrewarmSeed: Equatable {
        let fileNumber: UInt64?
        let ranges: [[Int64]]
    }

    nonisolated static func publishedPrewarmSeed(_ work: PrewarmSeedWork) -> PublishedPrewarmSeed? {
        guard let marker = CloudPlaybackSource.PrewarmMarker.read(from: work.marker),
              let attributes = try? FileManager.default.attributesOfItem(atPath: work.partial.path) else { return nil }
        return PublishedPrewarmSeed(
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            ranges: marker.ranges
        )
    }

    /// Stages `work` and returns the audio bytes written. The staged file
    /// starts as a copy-on-write clone of the seed on disk, so growing a seed
    /// writes only the ranges it is missing; the published seed stays as it is
    /// until `publishPrewarmSeed` swaps the new one in.
    nonisolated static func writePrewarmSeed(_ work: PrewarmSeedWork) throws -> Int64 {
        try? FileManager.default.createDirectory(
            at: work.partial.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // 写 sparse partial: head 在 offset 0, tail 在 fileSize-tail.count
        // (中间 byte hole, file system 自动 sparse, 不占实际空间)
        let head = Int64(work.head.count), fileSize = work.fileSize
        let tail = work.tail.suffix(Int(max(0, fileSize - head)))
        var pieces = [(range: 0..<head, bytes: work.head)]
        if !tail.isEmpty { pieces.append((range: (fileSize - Int64(tail.count))..<fileSize, bytes: tail)) }
        let stored = stageCloneOfPublishedSeed(work, pieces: pieces)
        if stored.isEmpty {
            try? FileManager.default.removeItem(at: work.stagedPartial)
            FileManager.default.createFile(atPath: work.stagedPartial.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: work.stagedPartial)
        var written: Int64 = 0
        for piece in pieces {
            for missing in CloudPlaybackSource.uncachedWriteRanges(requested: piece.range, cachedRanges: stored) {
                let length = missing.upperBound - missing.lowerBound
                try handle.seek(toOffset: UInt64(missing.lowerBound))
                try handle.write(contentsOf: piece.bytes
                    .dropFirst(Int(missing.lowerBound - piece.range.lowerBound))
                    .prefix(Int(length)))
                written += length
            }
        }
        try handle.close()
        // A longer head or tail already on disk stays, so two seeds of one
        // song end up the same whichever is published last.
        let headCount = stored.reduce(head) { $1.lowerBound == 0 ? max($0, $1.upperBound) : $0 }
        let tailStart = stored.reduce(fileSize - Int64(tail.count)) { $1.upperBound == fileSize ? min($0, $1.lowerBound) : $0 }
        // marker JSON 必须最后写 —— 如果中间崩溃, 没 marker 就不信任 partial。
        let m = CloudPlaybackSource.PrewarmMarker(
            v: CloudPlaybackSource.PrewarmMarker.currentVersion,
            ranges: AudioCachePrewarmSeedPolicy.seedRanges(
                headCount: headCount,
                tailCount: max(0, fileSize - max(headCount, tailStart)),
                fileSize: fileSize
            )
        )
        try m.write(to: work.stagedMarker)
        return written
    }

    /// Clones the published seed to the staging path and returns the ranges it
    /// holds. Empty when there is no seed, the volume cannot clone, or any byte
    /// shared with `pieces` differs: playback may claim or replace that file at
    /// any time, and the remote file may have changed, so a seed is only built
    /// on when it agrees with the bytes being added.
    nonisolated private static func stageCloneOfPublishedSeed(
        _ work: PrewarmSeedWork,
        pieces: [(range: Range<Int64>, bytes: Data)]
    ) -> [Range<Int64>] {
        guard let stored = CloudPlaybackSource.PrewarmMarker.read(from: work.marker)?.swiftRanges,
              stored.contains(where: { $0.lowerBound == 0 }),
              work.fileSize <= 0 || stored.allSatisfy({ $0.upperBound <= work.fileSize }),
              copyfile(
                  work.partial.path, work.stagedPartial.path, nil,
                  copyfile_flags_t(COPYFILE_CLONE_FORCE)
              ) == 0,
              let handle = try? FileHandle(forReadingFrom: work.stagedPartial) else { return [] }
        defer { try? handle.close() }
        for range in stored {
            for piece in pieces where piece.range.overlaps(range) {
                let shared = range.clamped(to: piece.range)
                let bytes = piece.bytes
                    .dropFirst(Int(shared.lowerBound - piece.range.lowerBound))
                    .prefix(Int(shared.upperBound - shared.lowerBound))
                guard Self.file(handle, holds: bytes, at: shared.lowerBound) else { return [] }
            }
        }
        // The marker may describe more than the file holds.
        guard let end = stored.map(\.upperBound).max(),
              let size = (try? FileManager.default.attributesOfItem(atPath: work.stagedPartial.path))?[.size] as? NSNumber,
              size.int64Value >= end else { return [] }
        return stored
    }

    /// 发布暂存的种子。只有在主 actor 上复核过没有播放会话持有目标路径之后
    /// 才会调用, 并且整段没有挂起点 —— 两次改名之间不会有新会话插进来。
    /// marker 最后发布: 中途失败留下的 partial 没有 marker, 本来就不被信任。
    ///
    /// The live audio is replaced in one step and only by staged files known to
    /// be there, so a publish that cannot finish leaves the live seed usable.
    nonisolated static func publishPrewarmSeed(_ work: PrewarmSeedWork) throws {
        guard FileManager.default.fileExists(atPath: work.stagedPartial.path),
              FileManager.default.fileExists(atPath: work.stagedMarker.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        // No marker may describe the file while it is being swapped.
        let liveMarker = try? Data(contentsOf: work.marker)
        try? FileManager.default.removeItem(at: work.marker)
        guard !FileManager.default.fileExists(atPath: work.marker.path) else { throw CocoaError(.fileWriteUnknown) }
        guard rename(work.stagedPartial.path, work.partial.path) == 0 else {
            let failure = CocoaError(.fileWriteUnknown)
            if let liveMarker { try? liveMarker.write(to: work.marker, options: .atomic) }
            throw failure
        }
        guard rename(work.stagedMarker.path, work.marker.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 只清理暂存文件。活跃会话自己的 `.partial` 与 marker 绝不能在这里删掉。
    nonisolated static func discardPrewarmSeed(_ work: PrewarmSeedWork) {
        try? FileManager.default.removeItem(at: work.stagedMarker)
        try? FileManager.default.removeItem(at: work.stagedPartial)
    }

    nonisolated private static func file(_ handle: FileHandle, holds bytes: Data, at offset: Int64) -> Bool {
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return false }
        var rest = bytes
        while !rest.isEmpty {
            let matched = autoreleasepool(invoking: { () -> Int in
                guard let read = try? handle.read(upToCount: min(rest.count, 256 * 1024)),
                      rest.prefix(read.count) == read else { return 0 }
                return read.count
            })
            guard matched > 0 else { return false }
            rest = rest.dropFirst(matched)
        }
        return true
    }
}

/// Seeds between staging and publishing. Cache files are removed off the main
/// actor too; removing a song's files withdraws its staged seeds, and the lock
/// keeps a publish from landing between the withdrawal and the removal.
enum PrewarmSeedStaging {
    private static let lock = NSLock()
    /// Keyed by `.partial` path; only seeds being written right now.
    nonisolated(unsafe) private static var staged: [String: Set<UUID>] = [:]

    static func begin(_ work: SourceManager.PrewarmSeedWork) {
        lock.lock()
        defer { lock.unlock() }
        staged[work.partial.path, default: []].insert(work.id)
    }

    /// Returns false when the song's cache was removed after `work` was staged.
    static func publish(_ work: SourceManager.PrewarmSeedWork) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard staged[work.partial.path]?.contains(work.id) == true else { return false }
        try SourceManager.publishPrewarmSeed(work)
        return true
    }

    static func withdraw(partialPath: String) {
        lock.lock()
        defer { lock.unlock() }
        staged[partialPath] = nil
    }

    /// Ends `work`, removing whatever it staged and did not publish.
    static func finish(_ work: SourceManager.PrewarmSeedWork) {
        lock.lock()
        staged[work.partial.path]?.remove(work.id)
        if staged[work.partial.path]?.isEmpty == true { staged[work.partial.path] = nil }
        lock.unlock()
        SourceManager.discardPrewarmSeed(work)
    }
}
