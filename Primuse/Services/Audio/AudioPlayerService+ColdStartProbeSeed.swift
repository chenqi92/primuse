import Foundation
import PrimuseKit

/// Collects contiguous head bytes (starting at offset 0) and the longest suffix
/// tail fetched from the network during a cold-start pre-playback container probe
/// so they can be seeded into `.partial` before `CloudPlaybackSource` opens.
final class ColdStartProbeByteCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let fileSize: Int64
    private let maxHeadBytes: Int
    private let maxTailBytes: Int
    private var head = Data()
    private var tail = Data()
    private var fetchedFromNetwork = false

    init(
        fileSize: Int64,
        maxHeadBytes: Int = RemoteMetadataReadPolicy.maximumHeadByteCount,
        maxTailBytes: Int = RemoteMetadataReadPolicy.maximumHeadByteCount
    ) {
        self.fileSize = fileSize
        self.maxHeadBytes = max(0, maxHeadBytes)
        self.maxTailBytes = max(0, maxTailBytes)
    }

    func record(offset: Int64, data: Data, fromNetwork: Bool) {
        guard !data.isEmpty, fileSize > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if fromNetwork {
            fetchedFromNetwork = true
        }
        if offset >= 0 {
            let currentHeadEnd = Int64(head.count)
            if offset <= currentHeadEnd {
                let newEnd = offset + Int64(data.count)
                if newEnd > currentHeadEnd, newEnd <= Int64(maxHeadBytes) {
                    let overlap = Int(currentHeadEnd - offset)
                    head.append(data.dropFirst(overlap))
                }
            }
            if offset + Int64(data.count) == fileSize,
               data.count <= maxTailBytes,
               data.count > tail.count {
                tail = data
            }
        } else {
            let suffixLength = min(-offset, fileSize)
            if Int64(data.count) == suffixLength,
               data.count <= maxTailBytes,
               data.count > tail.count {
                tail = data
            }
        }
    }

    func snapshotIfNetworkFetched() -> (head: Data, tail: Data)? {
        lock.lock()
        defer { lock.unlock() }
        guard fetchedFromNetwork, (!head.isEmpty || !tail.isEmpty) else { return nil }
        return (head, tail)
    }
}

extension AudioPlayerService {
    /// Probes an uncached M4A/MP4/ALAC track's container audio profile while
    /// preserving any network-fetched head/tail bytes in `.partial` so opening
    /// `CloudPlaybackSource` right afterward does not re-fetch them.
    func probeRemoteSystemAudioProfiles(
        for song: Song,
        url: URL
    ) async throws -> [ISOBaseMediaAudioProfile] {
        let collector = ColdStartProbeByteCollector(fileSize: song.fileSize)
        let manager = sourceManager
        let shouldSeed = !isExternalURLItem(song)
            && !url.isFileURL
            && song.sourceID != Self.dlnaSourceID
        let profiles = try await ISOBaseMediaAudioProfileParser.readRemote(fileSize: song.fileSize) { offset, length in
            if shouldSeed, let manager,
               let seeded = await manager.prewarmedBytes(for: song, offset: offset, length: length) {
                collector.record(offset: offset, data: seeded, fromNetwork: false)
                return seeded
            }
            let data = try await self.fetchSystemAudioMetadataRange(
                for: song, url: url, offset: offset, length: length
            )
            if shouldSeed {
                collector.record(offset: offset, data: data, fromNetwork: true)
            }
            return data
        }
        if shouldSeed, let manager, let captured = collector.snapshotIfNetworkFetched() {
            await manager.seedColdStartProbeBytes(
                song: song,
                head: captured.head,
                tail: captured.tail,
                fileSize: song.fileSize
            )
        }
        return profiles
    }
}
