import Foundation

/// Adaptive byte-range window sizing for cold-start online playback.
///
/// A uniform 1 MiB chunk forces the initial container/frame probe at offset 0
/// (and any MP3 ID3v1 tail probe) to wait for a full megabyte before the
/// decoder can emit its first PCM frames. Starting with a 128 KiB head slice,
/// immediately bridging `[128 KiB, 1 MiB)` back onto the 1 MiB steady grid,
/// and bounding tail tag probes to 64 KiB cuts cold-start payload transfer by
/// 87.5%–93.75% without fragmenting steady sequential reads.
public enum CloudStartupChunkPolicy {
    public static let startupChunkBytes: Int64 = 128 * 1_024
    public static let tailProbeBytes: Int64 = 64 * 1_024

    public static func effectiveStartupHeadBytes(
        configured: Int64?,
        steadyChunkBytes: Int64
    ) -> Int64? {
        guard let configured, configured > 0 else { return nil }
        let steady = max(1, steadyChunkBytes)
        return configured < steady ? configured : nil
    }

    public static func tailPrefetchRange(
        totalLength: Int64,
        steadyChunkBytes: Int64,
        usesCompactTailProbe: Bool
    ) -> Range<Int64>? {
        let steady = max(1, steadyChunkBytes)
        guard totalLength > steady * 2 else { return nil }
        if usesCompactTailProbe {
            let probe = min(tailProbeBytes, steady)
            let start = max(steady, totalLength - probe)
            return start < totalLength ? start..<totalLength : nil
        }
        let start = ((totalLength - 1) / steady) * steady
        return start < totalLength ? start..<totalLength : nil
    }

    public static func fetchWindow(
        forOffset offset: Int64,
        totalLength: Int64,
        steadyChunkBytes: Int64,
        startupHeadBytes: Int64?,
        usesCompactTailProbe: Bool = false
    ) -> Range<Int64> {
        guard totalLength > 0 else { return 0..<0 }
        let clampedOffset = max(0, min(offset, totalLength - 1))
        let steady = max(1, steadyChunkBytes)

        if let head = effectiveStartupHeadBytes(
            configured: startupHeadBytes,
            steadyChunkBytes: steady
        ) {
            if clampedOffset < head {
                return 0..<min(head, totalLength)
            }
            if clampedOffset < steady {
                return head..<min(steady, totalLength)
            }
        }

        if usesCompactTailProbe,
           let tailRange = tailPrefetchRange(
               totalLength: totalLength,
               steadyChunkBytes: steady,
               usesCompactTailProbe: true
           ),
           clampedOffset >= tailRange.lowerBound {
            return tailRange
        }

        let align = (clampedOffset / steady) * steady
        let end = min(align + steady, totalLength)
        return align..<end
    }

    /// Returns up to `count` sequential windows following the window that
    /// contains `currentReadOffset`.
    public static func nextPrefetchWindows(
        afterReadOffset currentReadOffset: Int64,
        count: Int,
        totalLength: Int64,
        steadyChunkBytes: Int64,
        startupHeadBytes: Int64?
    ) -> [Range<Int64>] {
        guard count > 0, totalLength > 0 else { return [] }
        let clamped = max(0, min(currentReadOffset, totalLength - 1))
        let current = fetchWindow(
            forOffset: clamped,
            totalLength: totalLength,
            steadyChunkBytes: steadyChunkBytes,
            startupHeadBytes: startupHeadBytes,
            usesCompactTailProbe: false
        )
        var cursor = current.upperBound
        var windows: [Range<Int64>] = []
        windows.reserveCapacity(count)
        while windows.count < count, cursor < totalLength {
            let next = fetchWindow(
                forOffset: cursor,
                totalLength: totalLength,
                steadyChunkBytes: steadyChunkBytes,
                startupHeadBytes: startupHeadBytes,
                usesCompactTailProbe: false
            )
            guard !next.isEmpty, next.upperBound > cursor else { break }
            windows.append(next)
            cursor = next.upperBound
        }
        return windows
    }
}
