import Foundation
import PrimuseKit
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension CachedArtworkView {
    /// Resolves artist portrait following strict precedence:
    /// Apple Music (AM artists only) / Source-owned > Custom artist scrapers > Fanart.tv BYOK > Wikimedia Commons > nil (borrowed song cover).
    nonisolated static func loadArtistPortrait(
        artistID: String,
        artistName: String,
        effectiveRef: String?,
        bucket: Bucket,
        cacheKey: String,
        sourceManager: SourceManager
    ) async -> PlatformImage? {
        let isAppleMusicArtist = await AppServices.shared.musicLibrary.artistHasAppleMusicSongsOffTheMain(
            artistID, allowCatalogEstimate: true
        )
        if let data = await ArtworkFetchService.shared.fetchArtistImage(
            artistName: artistName, artistID: artistID, isAppleMusicArtist: isAppleMusicArtist),
           let image = finalize(data: data, bucket: bucket, cacheKey: cacheKey) {
            return image
        }

        let owned = SourceOwnedArtworkReference.resolve(effectiveRef)
        let baseID = owned.map { _ in
            SubsonicArtistArtworkRequest.cacheID(artistID: artistID, reference: effectiveRef ?? "")
        } ?? artistID
        let pixels = ArtistArtworkResolutionPolicy.requestedPixels(for: bucket.maximumPixels)
        let requestedID = ArtistArtworkResolutionPolicy.cacheID(baseID: baseID, maximumPixels: pixels)
        let isServerArtist = SubsonicArtistArtworkRequest.isServerArtist(effectiveRef)
        let store = MetadataAssetStore.shared
        let result = await ArtistArtworkResolutionPolicy.resolve(
            cached: {
                await store.cachedArtistImage(
                    forArtistID: requestedID,
                    maximumAge: isServerArtist ? SubsonicArtistArtworkRequest.refreshInterval : nil
                )
            },
            fetch: {
                guard let owned else { return nil }
                return await sourceManager.artworkData(
                    for: owned.reference,
                    sourceID: owned.sourceID,
                    maximumBytes: maximumSourceArtworkBytes,
                    purpose: pixels > SubsonicArtworkPolicy.thumbnailPixels ? .fullResolution : .thumbnail
                )
            },
            store: { data in _ = await store.storeArtistImage(data, forArtistID: requestedID) },
            fallback: {
                for fallbackID in [requestedID, baseID, artistID] {
                    if let data = await store.cachedArtistImage(forArtistID: fallbackID),
                       !isServerArtist || !SourceArtworkDataValidator.isDefaultArtistPlaceholder(data) {
                        return data
                    }
                }
                guard pixels > SubsonicArtworkPolicy.thumbnailPixels, let owned,
                      !Task.isCancelled,
                      let data = await sourceManager.artworkData(
                        for: owned.reference,
                        sourceID: owned.sourceID,
                        maximumBytes: maximumSourceArtworkBytes,
                        purpose: .thumbnail
                      ), !Task.isCancelled else { return nil }
                _ = await store.storeArtistImage(data, forArtistID: baseID)
                return data
            }
        )
        if let result {
            return decode(result.data, bucket: bucket)
        }
        // Fallback to cached custom artist scraper or Fanart.tv BYOK portrait (local cache only, no passive network).
        if let customOrFanart = await ArtistFanartAssetLoader.shared.cachedPortraitData(forArtistKey: artistName) {
            return decode(customOrFanart, bucket: bucket)
        }
        // Fallback to cached open-licensed Wikimedia Commons portrait if already fetched by the user.
        if let portrait = await MainActor.run(body: { ArtistMetadataStore.shared.record(forArtistName: artistName)?.portrait }),
           let cachedCommons = await ArtistCommonsPortraitLoader.shared.cachedImage(for: portrait) {
            #if os(iOS) || os(tvOS)
            return UIImage(cgImage: cachedCommons.cgImage)
            #elseif os(macOS)
            return NSImage(cgImage: cachedCommons.cgImage, size: NSSize(width: cachedCommons.cgImage.width, height: cachedCommons.cgImage.height))
            #endif
        }
        return nil
    }
}
