import Foundation
import SwiftUI
import ImageIO
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import PrimuseKit

/// Per-song dominant-color cache. Used by HomeView's recommendation /
/// continue-listening cards to tint their backgrounds with a soft
/// gradient pulled from the song's cover art — the "your music drives
/// the visuals" idea, no static decoration art needed.
///
/// Distinct from `ThemeService` (global accent for the currently
/// playing song): this never mutates app-wide state. Each card asks
/// for its own song's tint, gets a `Color?` back; the provider
/// schedules background extraction on first request and caches the
/// result for the rest of the app session.
@MainActor
@Observable
final class CoverTintProvider {
    /// In-memory cache: songID → derived tint. Reset on memory
    /// pressure via `clearCache()`. Covers don't change often, so a
    /// cold launch + extract pass for ~12 visible cards is cheap and
    /// the cache stays warm afterwards.
    private var cache: [String: ImmersiveArtworkPalette] = [:]
    /// A valid cover was decoded but contained no representative chromatic
    /// region. Remembering that negative result avoids re-decoding grayscale
    /// artwork every time HomeView refreshes.
    private var noColorCache: Set<String> = []
    private var inFlight: Set<String> = []
    private var invalidatedWhileInFlight: Set<String> = []
    /// Latest Home inputs let an artwork cache notification retry immediately
    /// even when the visible song identity itself did not change.
    // crash-pattern: allow library-array-property 首页卡片封面取色重试缓冲,按先进先出限制至多 512 首(Self.maxKnownSongs)
    private var knownSongs: [String: Song] = [:]
    private var knownSongOrder: [String] = []
}

extension CoverTintProvider {
    static let maxKnownSongs = 512

    private func recordKnownSong(_ song: Song) {
        if knownSongs[song.id] == nil {
            while knownSongOrder.count >= Self.maxKnownSongs {
                let evicted = knownSongOrder.removeFirst()
                knownSongs.removeValue(forKey: evicted)
            }
            knownSongOrder.append(song.id)
        }
        knownSongs[song.id] = song
    }

    /// Synchronous read. Returns the cached tint if extraction has
    /// finished. Returns nil while computation is pending — callers
    /// fall back to plain Material until the cache fills in, at which
    /// point @Observable triggers a re-render.
    func tint(forSongID songID: String) -> Color? {
        cache[songID]?.primary
    }

    /// 沉浸播放器使用完整的明暗双色，而不是把一个固定色套到所有场景。
    func palette(forSongID songID: String) -> ImmersiveArtworkPalette? {
        cache[songID]
    }

    func hasAnalyzedColorlessArtwork(forSongID songID: String) -> Bool {
        noColorCache.contains(songID)
    }

    /// Schedule background extraction for any songs not already
    /// cached. Idempotent — safe to call on every body re-eval.
    func prepare(_ songs: [Song]) {
        for song in songs {
            recordKnownSong(song)
        }
        let pending = songs.filter {
            cache[$0.id] == nil
                && !noColorCache.contains($0.id)
                && !inFlight.contains($0.id)
        }
        guard !pending.isEmpty else { return }

        let pendingIDs = Set(pending.map(\.id))
        inFlight.formUnion(pendingIDs)
        Task.detached(priority: .utility) {
            // Read/decode the small visible set serially on one utility task.
            // Publishing one completed dictionary avoids re-evaluating the
            // entire HomeView once for every individual cover tint.
            var extracted: [String: ImmersiveArtworkPalette] = [:]
            var noColorIDs: Set<String> = []
            extracted.reserveCapacity(pending.count)
            for song in pending {
                guard !Task.isCancelled else { break }
                let result = await Self.computeTint(
                    songID: song.id,
                    coverFileName: song.coverArtFileName
                )
                if let palette = result.palette {
                    extracted[song.id] = palette
                } else if result.analyzedImage {
                    noColorIDs.insert(song.id)
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                let invalidated = self.invalidatedWhileInFlight.intersection(pendingIDs)
                let validIDs = pendingIDs.subtracting(invalidated)
                let validExtracted = extracted.filter { validIDs.contains($0.key) }
                if !validExtracted.isEmpty {
                    var nextCache = self.cache
                    nextCache.merge(validExtracted) { _, new in new }
                    self.cache = nextCache
                }
                self.noColorCache.formUnion(noColorIDs.intersection(validIDs))
                self.inFlight.subtract(pendingIDs)
                self.invalidatedWhileInFlight.subtract(pendingIDs)
                if !invalidated.isEmpty {
                    self.prepare(invalidated.compactMap { self.knownSongs[$0] })
                }
            }
        }
    }

    func clearCache() {
        cache.removeAll(keepingCapacity: false)
        noColorCache.removeAll(keepingCapacity: false)
        invalidatedWhileInFlight.formUnion(inFlight)
    }

    /// Artwork writes and replacements invalidate both positive and negative
    /// results. Notifications without song identities conservatively clear the
    /// small session cache because their object may be a legacy filename.
    func invalidateArtwork(from notification: Notification) {
        var songIDs = Set(notification.userInfo?["songIDs"] as? [String] ?? [])
        if let songID = notification.userInfo?["songID"] as? String {
            songIDs.insert(songID)
        }
        if notification.name == .primuseArtworkDidCache,
           let songID = notification.object as? String {
            songIDs.insert(songID)
        }
        guard !songIDs.isEmpty else {
            clearCache()
            prepare(Array(knownSongs.values))
            return
        }
        // 只在确有这一项时才删：对观察属性做一次删除，哪怕键不存在也会通知所有读过
        // 取色的卡片重画。冷启动时封面一张张缓存好，每张都会发这个通知。
        var affected: [Song] = []
        for songID in songIDs {
            if cache[songID] != nil { cache.removeValue(forKey: songID) }
            if noColorCache.contains(songID) { noColorCache.remove(songID) }
            if inFlight.contains(songID) {
                invalidatedWhileInFlight.insert(songID)
            }
            if let song = knownSongs[songID] { affected.append(song) }
        }
        prepare(affected)
    }

    /// Off-main extraction. Mirrors ThemeService's load-then-extract
    /// flow: try songID-derived hashed filename first, fall back to
    /// the legacy filename column. `MetadataAssetStore.readCoverData`
    /// is `nonisolated`, so no actor hop needed.
    nonisolated private static func computeTint(
        songID: String,
        coverFileName: String?
    ) async -> (palette: ImmersiveArtworkPalette?, analyzedImage: Bool) {
        let hashedName = MetadataAssetStore.shared.expectedCoverFileName(for: songID)
        let names = [hashedName, coverFileName].compactMap { $0 }.filter {
            !$0.isEmpty && !$0.contains("/") && !$0.contains("://")
        }
        for name in names {
            guard let identity = MetadataAssetStore.shared.coverContentIdentifier(named: name) else { continue }
            // Legacy files use size/mtime identities, which are only unique within a filename.
            let key = identity.hasPrefix("sha256:") ? identity : name + ":" + identity
            let result = await ArtworkTintCache.shared.palette(identity: key) {
                MetadataAssetStore.shared.readCoverData(named: name)
            }
            if result.analyzedImage { return result }
        }
        return (nil, false)
    }
}

actor ArtworkTintCache {
    static let shared = ArtworkTintCache()
    private struct Entry {
        let palette: ImmersiveArtworkPalette?
    }
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let capacity: Int

    init(capacity: Int = 256) { self.capacity = max(1, capacity) }

    func palette(identity: String, load: @Sendable () -> Data?) -> (palette: ImmersiveArtworkPalette?, analyzedImage: Bool) {
        if let entry = entries[identity] { return (entry.palette, true) }
        guard let data = load(), let image = Self.thumbnail(data: data) else { return (nil, false) }
        let result = ThemeService.extractDominantColor(from: image).map {
            ImmersiveArtworkPalette(primary: $0.accent, secondary: $0.secondaryDark)
        }
        if order.count >= capacity { entries.removeValue(forKey: order.removeFirst()) }
        entries[identity] = Entry(palette: result)
        order.append(identity)
        return (result, true)
    }

    nonisolated static func thumbnail(data: Data) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 80,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: image, size: .zero)
        #else
        return UIImage(cgImage: image)
        #endif
    }
}
