import Foundation
import Testing
@testable import PrimuseKit

@Suite("Smart shuffle policy")
struct SmartShufflePolicyTests {
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func descriptor(
        _ id: String,
        artist: String? = nil,
        album: String? = nil,
        genre: String? = nil,
        year: Int? = nil,
        loudness: Double? = nil
    ) -> SmartShuffleTrackDescriptor {
        SmartShuffleTrackDescriptor(
            songID: id,
            artistKey: artist,
            albumKey: album,
            genreKey: genre,
            year: year,
            loudnessDB: loudness
        )
    }

    private static func consecutiveMatches(
        in tracks: [SmartShuffleTrackDescriptor],
        key: (SmartShuffleTrackDescriptor) -> String?
    ) -> Int {
        guard tracks.count > 1 else { return 0 }
        var count = 0
        for idx in 1..<tracks.count {
            if let a = key(tracks[idx - 1]), let b = key(tracks[idx]), a == b {
                count += 1
            }
        }
        return count
    }

    @Test("Arrange always returns a deterministic permutation")
    func arrangeIsDeterministicPermutation() {
        let tracks = (0..<120).map { i in
            Self.descriptor(
                "s\(i)",
                artist: "a\(i % 10)",
                album: "al\(i % 20)",
                genre: i.isMultiple(of: 2) ? "rock" : "jazz",
                year: 1990 + (i % 35),
                loudness: -10.0 + Double(i % 8)
            )
        }
        let first = SmartShufflePolicy.arrange(tracks, descriptor: { $0 })
        let second = SmartShufflePolicy.arrange(tracks, descriptor: { $0 })
        #expect(first == second)
        #expect(first.count == tracks.count)
        #expect(Set(first.map(\.songID)) == Set(tracks.map(\.songID)))
    }

    @Test("Frozen prefix and ShuffleLinkGraph chains stay intact")
    func preservesFrozenPrefixAndLinkedChains() {
        let tracks = [
            Self.descriptor("lead0", artist: "a0", album: "al0", genre: "rock"),
            Self.descriptor("lead1", artist: "a0", album: "al0", genre: "rock"),
            Self.descriptor("c0", artist: "a0", album: "al0", genre: "rock"),
            Self.descriptor("c1", artist: "a0", album: "al0", genre: "rock"),
            Self.descriptor("c2", artist: "a0", album: "al0", genre: "rock"),
            Self.descriptor("x1", artist: "a1", album: "al1", genre: "jazz"),
            Self.descriptor("x2", artist: "a2", album: "al2", genre: "jazz"),
            Self.descriptor("x3", artist: "a3", album: "al3", genre: "pop"),
            Self.descriptor("x4", artist: "a4", album: "al4", genre: "pop"),
        ]
        let graph = ShuffleLinkGraph(
            nextLinks: ["lead0": "lead1", "c0": "c1", "c1": "c2"],
            previousLinks: [:]
        )
        var feedback = SmartShuffleSessionFeedback()
        feedback.recordEarlySkip(tracks[0])

        // Freezing index 0 must also freeze lead1 because lead0 -> lead1 is linked.
        let arranged = SmartShufflePolicy.arrange(
            tracks,
            preservingLeadingCount: 1,
            linkGraph: graph,
            feedback: feedback,
            descriptor: { $0 }
        )
        let ids = arranged.map(\.songID)
        #expect(Array(ids.prefix(2)) == ["lead0", "lead1"])
        let c0Index = ids.firstIndex(of: "c0")
        #expect(c0Index != nil)
        if let idx = c0Index {
            #expect(Array(ids[idx..<(idx + 3)]) == ["c0", "c1", "c2"])
        }
        // Because a0 was skipped and immediately preceded the mutable tail, other artists come first.
        #expect(ids[2] != "c0")
        #expect(Set(ids) == Set(tracks.map(\.songID)))
    }

    @Test("Anti-clumping dramatically reduces back-to-back artist and album repeats")
    func antiClumpingSpreadsArtistsAndAlbums() {
        // 10 artists x 2 albums x 6 tracks = 120 tracks, heavily weighted toward a0.
        var tracks: [SmartShuffleTrackDescriptor] = []
        var candidates: [ShuffleCandidate] = []
        for artist in 0..<10 {
            for album in 0..<2 {
                for track in 0..<6 {
                    let id = "a\(artist)-al\(album)-t\(track)"
                    tracks.append(Self.descriptor(
                        id,
                        artist: "a\(artist)",
                        album: "a\(artist)-al\(album)",
                        genre: artist < 5 ? "rock" : "jazz",
                        year: 2000 + artist
                    ))
                    candidates.append(ShuffleCandidate(
                        songID: id,
                        artistKey: "a\(artist)",
                        serverPlayCount: artist == 0 ? 15 : 0
                    ))
                }
            }
        }
        let counts = ShufflePlayCounts(localCounts: [:], countedSongs: candidates)
        let byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.songID, $0) })

        var rawArtistClumps = 0
        var arrangedArtistClumps = 0
        var rawAlbumClumps = 0
        var arrangedAlbumClumps = 0
        var frequentInTop30 = 0

        for seed in UInt64(1)...15 {
            var gen = SeededGenerator(state: seed)
            let raw = WeightedShufflePolicy.shuffled(
                candidates,
                preference: .frequentArtists,
                counts: counts,
                candidate: { $0 },
                using: &gen
            ).compactMap { byID[$0.songID] }
            let arranged = SmartShufflePolicy.arrange(raw, descriptor: { $0 })

            rawArtistClumps += Self.consecutiveMatches(in: raw, key: \.artistKey)
            arrangedArtistClumps += Self.consecutiveMatches(in: arranged, key: \.artistKey)
            rawAlbumClumps += Self.consecutiveMatches(in: raw, key: \.albumKey)
            arrangedAlbumClumps += Self.consecutiveMatches(in: arranged, key: \.albumKey)
            frequentInTop30 += arranged.prefix(30).filter { $0.artistKey == "a0" }.count
        }

        #expect(rawArtistClumps > 20)
        #expect(arrangedArtistClumps < rawArtistClumps / 5)
        #expect(arrangedAlbumClumps <= rawAlbumClumps / 5)
        // With a 6-track artist cooldown window, a0 spaces to ~1 every 6 songs (~4.5–5 in top 30),
        // well above the uniform expectation (3 per 30) while eliminating clumps.
        #expect(Double(frequentInTop30) / 15.0 > 4.2)
    }

    @Test("Single-artist shuffle spreads albums; single-album shuffle preserves input order")
    func singleArtistAndSingleAlbumDegradeGracefully() {
        // Single artist, 5 albums x 4 tracks, clumped by album in input.
        let singleArtist = (0..<20).map { i in
            Self.descriptor("s\(i)", artist: "solo", album: "al\(i / 4)")
        }
        let spread = SmartShufflePolicy.arrange(singleArtist, descriptor: { $0 })
        #expect(Self.consecutiveMatches(in: spread, key: \.albumKey) == 0)

        // Single album: every candidate shares artist & album -> original order preserved untouched.
        let singleAlbum = (0..<12).map { i in
            Self.descriptor("t\(i)", artist: "solo", album: "one-album", genre: "rock", year: 1995)
        }
        let unchanged = SmartShufflePolicy.arrange(singleAlbum, descriptor: { $0 })
        #expect(unchanged == singleAlbum)

        // High-share artist (12 of 36 tracks = 33%) must be woven evenly without a tail dump.
        var skewed: [SmartShuffleTrackDescriptor] = []
        for i in 0..<12 {
            skewed.append(Self.descriptor("dom-\(i)", artist: "dominant", album: i < 6 ? "d1" : "d2", genre: "jazz"))
        }
        for i in 0..<24 {
            skewed.append(Self.descriptor("other-\(i)", artist: "band-\(i % 6)", album: "alb-\(i % 6)", genre: "rock"))
        }
        for seed in UInt64(1)...10 {
            var gen = SeededGenerator(state: seed)
            let arranged = SmartShufflePolicy.arrange(skewed.shuffled(using: &gen), descriptor: { $0 })
            #expect(Self.consecutiveMatches(in: arranged, key: \.artistKey) == 0)
        }
    }

    @Test("Recency decay suppresses recently heard songs and artists and breaks frequent-song loops")
    func recencyDecayAndFrequentSongLoopBreaking() {
        let now: TimeInterval = 1_750_000_000
        let recency = SmartShuffleRecency(
            events: [
                ("justPlayed", "artistRecent", now - 30 * 60),       // 30m ago
                ("halfDayAgo", "artistHalfDay", now - 10 * 3600),    // 10h ago
                ("threeDaysAgo", "artistOld", now - 3 * 86_400),     // 3d ago
                ("tenDaysAgo", "artistOlder", now - 10 * 86_400),    // 10d ago
                ("twentyDaysAgo", "artistAncient", now - 20 * 86_400), // outside 14d
            ],
            referenceTimestamp: now
        )
        #expect(recency.songMultiplier(songID: "justPlayed") == 0.08)
        #expect(recency.songMultiplier(songID: "halfDayAgo") == 0.25)
        #expect(recency.songMultiplier(songID: "threeDaysAgo") == 0.55)
        #expect(recency.songMultiplier(songID: "tenDaysAgo") == 0.80)
        #expect(recency.songMultiplier(songID: "twentyDaysAgo") == 1.0)
        #expect(recency.songMultiplier(songID: "neverPlayed") == 1.0)

        #expect(recency.artistMultiplier(artistKey: "artistRecent") == 0.40)
        #expect(recency.artistMultiplier(artistKey: "artistHalfDay") == 0.70)
        #expect(recency.artistMultiplier(artistKey: "artistOld") == 1.0)

        // A 30-play favorite heard 30m ago should yield to a 15-play favorite last heard 10d ago.
        let signals = SmartShuffleSignals(recency: recency)
        let tiredFavoriteWeight = WeightedShufflePolicy.weight(playCount: 30, preference: .frequentSongs)
            * signals.multiplier(songID: "justPlayed", artistKey: "artistRecent", albumID: nil, preference: .frequentSongs)
        let freshFavoriteWeight = WeightedShufflePolicy.weight(playCount: 15, preference: .frequentSongs)
            * signals.multiplier(songID: "tenDaysAgo", artistKey: "artistOlder", albumID: nil, preference: .frequentSongs)
        #expect(freshFavoriteWeight > tiredFavoriteWeight * 4.0)
    }

    @Test("Album-size dampening reduces oversized OST dominance and liked boost respects rare modes")
    func albumSizeDampeningAndLikedBoost() {
        #expect(SmartShuffleSignals.albumSizeMultiplier(trackCount: 10) == 1.0)
        #expect(SmartShuffleSignals.albumSizeMultiplier(trackCount: 12) == 1.0)
        #expect(SmartShuffleSignals.albumSizeMultiplier(trackCount: 60) < 0.6)
        #expect(SmartShuffleSignals.albumSizeMultiplier(trackCount: 100) < 0.5)

        let liked: Set<String> = ["liked1"]
        let signals = SmartShuffleSignals(
            isLiked: { liked.contains($0) },
            oversizedAlbumTrackCounts: ["ost": 80]
        )
        // Completely random (.uniform) must stay strictly unweighted (multiplier == 1.0).
        #expect(signals.multiplier(songID: "liked1", artistKey: nil, albumID: nil, preference: .uniform) == 1.0)
        #expect(signals.multiplier(songID: "liked1", artistKey: nil, albumID: "ost", preference: .uniform) == 1.0)
        #expect(signals.multiplier(songID: "liked1", artistKey: nil, albumID: nil, preference: .frequentSongs) == 1.35)
        #expect(signals.multiplier(songID: "liked1", artistKey: nil, albumID: nil, preference: .rareSongs) == 1.0)
        #expect(signals.multiplier(songID: "liked1", artistKey: nil, albumID: nil, preference: .rareArtists) == 1.0)

        // Statistical check: 80-track OST vs 80 tracks across eight 10-track studio albums.
        let ostIDs = (0..<80).map { "ost-\($0)" }
        let studioIDs = (0..<80).map { "studio-\($0)" }
        let allIDs = ostIDs + studioIDs
        let ostSet = Set(ostIDs)
        var rawOSTInTop30 = 0
        var dampenedOSTInTop30 = 0
        for seed in UInt64(10)...30 {
            var g1 = SeededGenerator(state: seed)
            var g2 = SeededGenerator(state: seed)
            let raw = allIDs.shuffled(using: &g1)
            let dampened = WeightedShufflePolicy.shuffled(
                allIDs,
                weight: { id in
                    signals.multiplier(
                        songID: id,
                        artistKey: nil,
                        albumID: ostSet.contains(id) ? "ost" : "small",
                        preference: .frequentSongs
                    )
                },
                using: &g2
            )
            rawOSTInTop30 += raw.prefix(30).filter { ostSet.contains($0) }.count
            dampenedOSTInTop30 += dampened.prefix(30).filter { ostSet.contains($0) }.count
        }
        #expect(dampenedOSTInTop30 < rawOSTInTop30 - 60)
    }

    @Test("Bounded arrangement window skips tail descriptors and keeps boundary link chains intact")
    func boundedArrangementWindowRespectsLimitAndLinks() {
        let total = 2_400
        let elements = (0..<total).map { i in
            Self.descriptor("t\(i)", artist: "a\(i % 4)", album: "al\(i % 6)")
        }
        let links = ShuffleLinkGraph(nextLinks: ["t999": "t1000"], previousLinks: [:])
        var evaluatedIndices: Set<String> = []
        let arranged = SmartShufflePolicy.arrange(
            elements,
            preservingLeadingCount: 0,
            linkGraph: links,
            maxArrangedCount: 1_000,
            descriptor: { item in
                evaluatedIndices.insert(item.songID)
                return item
            }
        )
        #expect(arranged.count == total)
        #expect(Set(arranged.map(\.songID)) == Set(elements.map(\.songID)))
        // Only the 1,000-track window (plus the 1 linked chain partner t1000 and lookahead probe t1001) is inspected.
        #expect(evaluatedIndices.count <= 1_002)
        // Linked boundary pair stays adjacent in exact order.
        let pos999 = arranged.firstIndex { $0.songID == "t999" }
        let pos1000 = arranged.firstIndex { $0.songID == "t1000" }
        #expect(pos999 != nil && pos1000 == pos999! + 1)
        // Tail beyond the arranged window stays verbatim.
        #expect(arranged[1_001...].map(\.songID) == elements[1_001...].map(\.songID))
    }

    @Test("Metadata smooth flow chains compatible tracks and breaks genre lock-in after 4 tracks")
    func metadataFlowAndGenreFatigue() {
        // Seed is Jazz (1998, -10 dB). Nearby candidates include a distant Metal (1965, -2 dB)
        // at offset 0 and a smooth Jazz (2000, -9.5 dB) at offset 2 -> smooth Jazz wins.
        let tracks = [
            Self.descriptor("seed", artist: "a0", album: "al0", genre: "jazz", year: 1998, loudness: -10.0),
            Self.descriptor("jarring", artist: "a1", album: "al1", genre: "metal", year: 1965, loudness: -2.0),
            Self.descriptor("other", artist: "a2", album: "al2", genre: "edm", year: 2022, loudness: -4.0),
            Self.descriptor("smooth", artist: "a3", album: "al3", genre: "jazz", year: 2000, loudness: -9.5),
        ]
        let arranged = SmartShufflePolicy.arrange(tracks, preservingLeadingCount: 1, descriptor: { $0 })
        #expect(arranged[1].songID == "smooth")

        // Genre fatigue: after 4 consecutive Jazz tracks in frozen history, Rock should break the tunnel.
        let fatigued = [
            Self.descriptor("j1", artist: "a1", album: "al1", genre: "jazz", year: 2000),
            Self.descriptor("j2", artist: "a2", album: "al2", genre: "jazz", year: 2000),
            Self.descriptor("j3", artist: "a3", album: "al3", genre: "jazz", year: 2000),
            Self.descriptor("j4", artist: "a4", album: "al4", genre: "jazz", year: 2000),
            Self.descriptor("j5", artist: "a5", album: "al5", genre: "jazz", year: 2000),
            Self.descriptor("rock1", artist: "a6", album: "al6", genre: "rock", year: 2000),
        ]
        let afterFatigue = SmartShufflePolicy.arrange(fatigued, preservingLeadingCount: 4, descriptor: { $0 })
        #expect(afterFatigue[4].songID == "rock1")
    }

    @Test("Early-skip classification and in-session queue steering")
    func earlySkipFeedbackBoundariesAndSteering() {
        #expect(SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 5, duration: 200))
        #expect(SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 19.9, duration: 200))
        #expect(!SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 20.0, duration: 200))
        #expect(!SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 15.0, duration: 40)) // 37.5% >= 35%
        #expect(!SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 4.0, duration: 12))  // short interlude
        #expect(SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 5.0, duration: 0))    // unknown duration
        #expect(!SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: 25.0, duration: 0))
        #expect(!SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: .nan, duration: 200))
        #expect(!SmartShuffleSessionFeedback.isEarlySkip(listenedSeconds: -1, duration: 200))

        var feedback = SmartShuffleSessionFeedback()
        let skipped = Self.descriptor("s0", artist: "a-skip", album: "al-skip", genre: "metal")
        feedback.recordEarlySkip(skipped)
        // Single skip penalizes artist & album, NOT other artists of the same genre.
        #expect(feedback.penalty(for: Self.descriptor("s1", artist: "a-skip", album: "al-other", genre: "pop")) < -4.0)
        #expect(feedback.penalty(for: Self.descriptor("s2", artist: "a-other", album: "al-skip", genre: "pop")) < -3.5)
        #expect(feedback.penalty(for: Self.descriptor("s3", artist: "a-other", album: "al-other", genre: "metal")) == 0)

        // Second skip in the same genre starts softly cooling down that genre.
        feedback.recordEarlySkip(Self.descriptor("s4", artist: "a-skip-2", album: "al-skip-2", genre: "metal"))
        #expect(feedback.penalty(for: Self.descriptor("s5", artist: "a-other", album: "al-other", genre: "metal")) <= -2.0)

        // Queue steering pushes skipped artist/album behind fresh tracks.
        let upcoming = [
            skipped,
            Self.descriptor("next-same-artist", artist: "a-skip", album: "al-other", genre: "rock"),
            Self.descriptor("next-same-metal", artist: "a-metal-3", album: "al-m3", genre: "metal"),
            Self.descriptor("next-fresh", artist: "a-fresh", album: "al-fresh", genre: "jazz"),
        ]
        let steered = SmartShufflePolicy.arrange(
            upcoming,
            preservingLeadingCount: 1,
            feedback: feedback,
            descriptor: { $0 }
        )
        #expect(steered[0].songID == "s0")
        #expect(steered[1].songID == "next-fresh")

        // Ring buffer stays bounded.
        var bounded = SmartShuffleSessionFeedback()
        for i in 0..<50 {
            bounded.recordEarlySkip(Self.descriptor("x\(i)", artist: "a\(i)"))
        }
        #expect(bounded.signals.count == SmartShuffleSessionFeedback.maxEntries)
    }

    @Test("Track descriptor normalizes placeholders, multi-genre, year, and ReplayGain without I/O")
    func trackDescriptorNormalization() {
        var resolver = ShuffleArtistKeyResolver()
        var song = Song(
            id: "song-1",
            title: "Track",
            albumTitle: "My Album",
            artistName: "Various Artists",
            duration: 180,
            fileFormat: .flac,
            filePath: "/remote/webdav/track.flac",
            sourceID: "webdav-1",
            genre: "Jazz; Soul",
            year: 1999
        )
        song.replayGainTrackGain = -7.5
        let desc = SmartShuffleTrackDescriptor.make(from: song, resolver: &resolver)
        #expect(desc.artistKey == nil)
        #expect(desc.albumKey == "title:my album")
        #expect(desc.genreKey == "jazz")
        #expect(desc.year == 1999)
        #expect(desc.loudnessDB == -7.5)

        var badMeta = Song(
            id: "song-2",
            title: "Bad",
            artistName: "Miles Davis",
            duration: 180,
            fileFormat: .mp3,
            filePath: "/remote/webdav/2.mp3",
            sourceID: "webdav-1",
            genre: "Unknown",
            year: 0
        )
        badMeta.replayGainTrackGain = .nan
        let desc2 = SmartShuffleTrackDescriptor.make(from: badMeta, resolver: &resolver)
        #expect(desc2.artistKey == "name:miles davis")
        #expect(desc2.genreKey == nil)
        #expect(desc2.year == nil)
        #expect(desc2.loudnessDB == nil)
    }
}
