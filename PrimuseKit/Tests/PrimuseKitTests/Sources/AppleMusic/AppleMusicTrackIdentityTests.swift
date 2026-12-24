import Testing
@testable import PrimuseKit

@Suite("Apple Music track identity")
struct AppleMusicTrackIdentityTests {
    @Test("Catalog ID resolves to its user-library ID")
    func resolvesAlternateCatalogID() {
        let library = AppleMusicTrackIdentity(
            itemID: "i.library-song",
            alternateIDs: ["1592372522"],
            title: "试听的纸船",
            artist: "陈样真",
            album: "试听的纸船",
            duration: 256
        )
        let playback = AppleMusicTrackIdentity(
            itemID: "1592372522",
            title: "試聽的紙船",
            artist: "陳樣真",
            album: "試聽的紙船",
            duration: 256
        )

        #expect(
            AppleMusicTrackIdentityIndex([library]).canonicalID(for: playback)
                == library.itemID
        )
    }

    @Test("Punctuation differences in multi-artist names remain matchable")
    func normalizesArtistPunctuation() {
        let library = AppleMusicTrackIdentity(
            itemID: "i.library-song",
            title: "纸船谣",
            artist: "刘拟声, 吴样宪 & 柯示良",
            album: "The Melody Sample, Vol. 8",
            duration: 241
        )
        let playback = AppleMusicTrackIdentity(
            itemID: "catalog-song",
            title: "纸船谣",
            artist: "刘拟声、吴样宪、柯示良",
            album: "The Melody Sample Vol. 8",
            duration: 241.4
        )

        #expect(
            AppleMusicTrackIdentityIndex([library]).canonicalID(for: playback)
                == library.itemID
        )
    }

    @Test("Ambiguous metadata never guesses a canonical song")
    func rejectsAmbiguousMetadata() {
        let candidates = [
            AppleMusicTrackIdentity(itemID: "i.one", title: "Intro", duration: 30),
            AppleMusicTrackIdentity(itemID: "i.two", title: "Intro", duration: 30),
        ]
        let playback = AppleMusicTrackIdentity(itemID: "catalog", title: "Intro", duration: 30)

        #expect(AppleMusicTrackIdentityIndex(candidates).canonicalID(for: playback) == nil)
    }

    @Test("ID overlap takes priority over a stronger metadata candidate")
    func prioritizesIDOverlap() {
        let exactIDCandidate = AppleMusicTrackIdentity(
            itemID: "i.exact",
            alternateIDs: ["catalog.playback"],
            title: "Different title"
        )
        let metadataCandidate = AppleMusicTrackIdentity(
            itemID: "i.metadata",
            title: "Playback title",
            artist: "Playback artist",
            album: "Playback album",
            duration: 240
        )
        let playback = AppleMusicTrackIdentity(
            itemID: "catalog.playback",
            title: metadataCandidate.title,
            artist: metadataCandidate.artist,
            album: metadataCandidate.album,
            duration: metadataCandidate.duration
        )
        let identityIndex = AppleMusicTrackIdentityIndex([exactIDCandidate, metadataCandidate])

        #expect(identityIndex.canonicalID(for: playback) == exactIDCandidate.itemID)
    }

    @Test("Repeated lookups reuse one canonical identity projection")
    func repeatedLookupsReuseIndex() {
        var projectionCount = 0
        let library = 0..<200
        let projectedLibrary = library.lazy.map { index in
            projectionCount += 1
            return AppleMusicTrackIdentity(
                itemID: "i.\(index)",
                alternateIDs: ["catalog.\(index)"],
                title: "Track \(index)",
                artist: "Artist \(index)",
                duration: Double(index + 120)
            )
        }
        let identityIndex = AppleMusicTrackIdentityIndex(projectedLibrary)

        for index in 0..<200 {
            let playback = AppleMusicTrackIdentity(
                itemID: "catalog.\(index)",
                title: "Track \(index)"
            )
            #expect(identityIndex.canonicalID(for: playback) == "i.\(index)")
        }

        #expect(identityIndex.count == library.count)
        #expect(projectionCount == library.count)
    }

    @Test("Merge preserves partial identities while replace prunes them")
    func invalidatesIndexForCacheUpdates() {
        let first = AppleMusicTrackIdentity(
            itemID: "i.first",
            alternateIDs: ["catalog.first"],
            title: "First"
        )
        let second = AppleMusicTrackIdentity(
            itemID: "i.second",
            alternateIDs: ["catalog.second"],
            title: "Second"
        )
        var identityIndex = AppleMusicTrackIdentityIndex([first])

        identityIndex.merge([second])
        #expect(identityIndex.canonicalID(for: first) == first.itemID)
        #expect(identityIndex.canonicalID(for: second) == second.itemID)

        identityIndex.replace(with: [second])
        #expect(identityIndex.canonicalID(for: first) == nil)
        #expect(identityIndex.canonicalID(for: second) == second.itemID)
    }

    @Test("Every song a name can stand for is offered, narrowed by what else is known")
    func offersPlausibleSongs() {
        let studio = AppleMusicTrackIdentity(
            itemID: "i.studio", alternateIDs: ["501"], title: "Tin Kite", artist: "Lantern Choir",
            album: "Harbour", duration: 210
        )
        let live = AppleMusicTrackIdentity(
            itemID: "i.live", title: "Tin Kite", artist: "Lantern Choir", album: "Live at the Pier", duration: 246
        )
        let index = AppleMusicTrackIdentityIndex([studio, live])
        func plausible(_ playback: AppleMusicTrackIdentity) -> (ids: Set<String>, agrees: Bool) {
            index.plausibleIDs(for: playback)
        }
        // An identifier settles it whatever the entry is called.
        let byID = plausible(.init(itemID: "501", title: "Another name"))
        #expect(byID.ids == ["i.studio"] && byID.agrees)
        // The system may show the artist alone, with the album, or nothing.
        for subtitle in ["Lantern Choir", "Lantern Choir — Harbour", nil] {
            let byName = plausible(.init(itemID: "", title: "tin kite", artist: subtitle))
            #expect(byName.ids == ["i.studio", "i.live"] && byName.agrees)
        }
        let byLength = plausible(.init(itemID: "777", title: "Tin Kite", artist: "Lantern Choir", duration: 245.5))
        #expect(byLength.ids == ["i.live"])
        let cover = plausible(.init(itemID: "", title: "Tin Kite", artist: "North Pier"))
        #expect(cover.ids.count == 2 && !cover.agrees)
        #expect(plausible(.init(itemID: "", title: "Salt Road", artist: "Lantern Choir")).ids.isEmpty)
    }

    @Test("Updating one identity removes stale ID and metadata references")
    func upsertInvalidatesPreviousReferences() {
        let previous = AppleMusicTrackIdentity(
            itemID: "i.library-song",
            alternateIDs: ["catalog.old"],
            title: "Old title",
            artist: "Artist"
        )
        let updated = AppleMusicTrackIdentity(
            itemID: previous.itemID,
            alternateIDs: ["catalog.new"],
            title: "New title",
            artist: "Artist"
        )
        var identityIndex = AppleMusicTrackIdentityIndex([previous])
        let previousPlayback = AppleMusicTrackIdentity(
            itemID: "catalog.old",
            title: previous.title,
            artist: previous.artist
        )
        let updatedPlayback = AppleMusicTrackIdentity(
            itemID: "catalog.new",
            title: updated.title,
            artist: updated.artist
        )

        identityIndex.upsert(updated)

        #expect(identityIndex.canonicalID(for: previousPlayback) == nil)
        #expect(identityIndex.canonicalID(for: updatedPlayback) == updated.itemID)
        #expect(identityIndex.count == 1)
    }

    @Test("Subscription loss preserves the library while preventing catalog synchronization")
    func subscriptionLossUsesNonDestructiveLocalFallback() {
        let access = AppleMusicLibraryAccess(storefrontCountryCode: "CN", canPlayCatalogContent: false, canBecomeSubscriber: true)
        #expect(!access.canPlayCatalogContent)
        #expect(!access.syncMode.shouldPruneMissingSongs)
        #expect(!access.syncMode.shouldReplaceMirrorPlaylist)
    }

    @Test("Storefront and subscription changes invalidate an in-flight library snapshot")
    func changedAccessCannotCommitOldSnapshot() {
        let access = AppleMusicLibraryAccess(storefrontCountryCode: "us", canPlayCatalogContent: true, canBecomeSubscriber: false)
        let normalized = AppleMusicLibraryAccess(storefrontCountryCode: "US", canPlayCatalogContent: true, canBecomeSubscriber: false)
        #expect(access.canCommit(comparedTo: normalized))
        #expect(access.syncMode.shouldPruneMissingSongs)
        var changed = normalized
        changed.storefrontCountryCode = "CN"
        #expect(!access.canCommit(comparedTo: changed))
        #expect(changed.storefrontChanged(since: "US"))
        #expect(!changed.storefrontChanged(since: nil))
        #expect(!changed.storefrontChanged(since: "cn"))
        changed = normalized
        changed.canPlayCatalogContent = false
        #expect(!access.canCommit(comparedTo: changed))
    }

    @Test("Partial fallback never authorizes destructive reconciliation")
    func partialFallbackIsNonDestructive() {
        #expect(AppleMusicLibrarySyncMode.authoritative.shouldPruneMissingSongs)
        #expect(AppleMusicLibrarySyncMode.authoritative.shouldReplaceMirrorPlaylist)
        #expect(!AppleMusicLibrarySyncMode.partialFallback.shouldPruneMissingSongs)
        #expect(!AppleMusicLibrarySyncMode.partialFallback.shouldReplaceMirrorPlaylist)
    }
}
