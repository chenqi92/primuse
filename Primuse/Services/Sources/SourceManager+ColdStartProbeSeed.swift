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
