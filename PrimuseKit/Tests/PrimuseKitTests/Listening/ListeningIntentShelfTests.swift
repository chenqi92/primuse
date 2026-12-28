import Foundation
import Testing
@testable import PrimuseKit

@Suite("Start listening shelf")
struct ListeningIntentShelfTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    /// 200 songs added yesterday: 80 jazz from the nineties, 60 pop, 40 rock, 20 untagged.
    private var library: [ListeningTestSong] {
        let added = now.addingTimeInterval(-86_400)
        var songs: [ListeningTestSong] = []
        for index in 0..<80 { songs.append(ListeningTestSong(id: "j\(index)", genre: "Jazz", year: 1994, dateAdded: added)) }
        for index in 0..<60 { songs.append(ListeningTestSong(id: "p\(index)", genre: "Pop", year: 2015, dateAdded: added)) }
        for index in 0..<40 { songs.append(ListeningTestSong(id: "r\(index)", genre: "Rock", year: 2003, dateAdded: added)) }
        for index in 0..<20 { songs.append(ListeningTestSong(id: "u\(index)", dateAdded: added)) }
        return songs
    }

    private func availability(_ songs: [ListeningTestSong]? = nil) throws -> ListeningIntentAvailability {
        try #require(ListeningIntentEngine.availability(
            songs: songs ?? library,
            intents: ListeningIntentShelfPolicy.builtInCatalog,
            history: .empty(now: now),
            libraryGeneration: 1
        ))
    }

    @Test("The first card resumes the music queue when there is one, otherwise plays anything")
    func leadCard() throws {
        let availability = try availability()
        let fresh = ListeningIntentShelfPolicy.row(
            availability: availability, configuration: .init(), resumeSongCount: nil
        )
        #expect(fresh.first?.intent == .builtIn(.anything))
        #expect(fresh.first?.role == .lead)
        #expect(fresh.first?.songCount == 200)

        let resuming = ListeningIntentShelfPolicy.row(
            availability: availability, configuration: .init(), resumeSongCount: 37
        )
        #expect(resuming.first?.intent == .builtIn(.resume))
        #expect(resuming.first?.songCount == 37)
        #expect(!fresh.dropFirst().contains { $0.intent == .builtIn(.anything) })
        // "Anything" is still on the spread-out grid, behind the cards that were there before.
        let resumingGrid = ListeningIntentShelfPolicy.row(
            availability: availability, configuration: .init(), resumeSongCount: 37, limit: .max
        )
        #expect(resumingGrid.last?.intent == .builtIn(.anything))
        #expect(resumingGrid.last?.role == .suggested)
    }

    @Test("Pausing and playing swap only the first card; the others keep their places")
    func tilesStayWhenTheLeadSwaps() throws {
        let availability = try availability()
        let order = ["builtin:rock", "builtin:anything", "builtin:pop", "builtin:jazz", "builtin:nineties"]
        for limit in [ListeningIntentShelfPolicy.rowLimit, .max] {
            let playing = ListeningIntentShelfPolicy.row(
                availability: availability, configuration: .init(), resumeSongCount: nil, order: order, limit: limit
            )
            let paused = ListeningIntentShelfPolicy.row(
                availability: availability, configuration: .init(), resumeSongCount: 12, order: order, limit: limit
            )
            let playingTiles = playing.dropFirst().map(\.id)
            let pausedTiles = paused.dropFirst().map(\.id)
            #expect(Array(pausedTiles.prefix(playingTiles.count)) == playingTiles)
            #expect(pausedTiles.dropFirst(playingTiles.count).allSatisfy { $0 == "builtin:anything" })
            #expect(ListeningIntentShelfPolicy.steadyTileCount(paused) == ListeningIntentShelfPolicy.steadyTileCount(playing))
        }

        // A full ten-card row has no room left at the end: "anything" stays off rather than pushing a card out.
        var big: [ListeningTestSong] = []
        for (offset, genre) in ["Jazz", "Pop", "Rock", "Electronic", "Classical", "Folk", "Rap", "Ambient", "Soundtrack"].enumerated() {
            for index in 0..<30 {
                big.append(ListeningTestSong(id: "\(genre)\(index)", genre: genre, year: 1980 + offset * 4, duration: 200))
            }
        }
        let crowded = try self.availability(big)
        let playing = ListeningIntentShelfPolicy.row(availability: crowded, configuration: .init(), resumeSongCount: nil)
        let paused = ListeningIntentShelfPolicy.row(availability: crowded, configuration: .init(), resumeSongCount: 12)
        #expect(Array(paused.dropFirst().map(\.id)) == Array(playing.dropFirst().map(\.id)))
        #expect(!paused.contains { $0.id == "builtin:anything" })

        // Hidden stays hidden.
        var hiding = ListeningIntentShelfConfiguration()
        hiding.setHidden(true, intentID: "builtin:anything")
        let hidden = ListeningIntentShelfPolicy.row(
            availability: availability, configuration: hiding, resumeSongCount: 12, limit: .max
        )
        #expect(!hidden.contains { $0.id == "builtin:anything" })
    }

    @Test("A pinned \"anything\" keeps its pinned place while \"resume\" leads")
    func pinnedAnythingWhileResuming() throws {
        var configuration = ListeningIntentShelfConfiguration()
        configuration.setPinned(true, intentID: "builtin:rock")
        configuration.setPinned(true, intentID: "builtin:anything")
        let paused = ListeningIntentShelfPolicy.row(
            availability: try availability(), configuration: configuration, resumeSongCount: 12, limit: .max
        )
        #expect(Array(paused.map(\.id).prefix(3)) == ["builtin:resume", "builtin:rock", "builtin:anything"])
        #expect(paused[2].isPinned)
        #expect(paused.filter { $0.id == "builtin:anything" }.count == 1)
        #expect(ListeningIntentShelfPolicy.steadyTileCount(paused) == paused.count - 1)
    }

    @Test("Suggestions follow lighting strength, skip dark and whole-library intents, and stop at ten")
    func suggestions() throws {
        let row = ListeningIntentShelfPolicy.row(
            availability: try availability(), configuration: .init(), resumeSongCount: nil
        )
        let ids = row.map(\.id)
        #expect(ids.count <= ListeningIntentShelfPolicy.rowLimit)
        // Jazz (80) before the nineties (80, later in the catalog) before pop (60) before rock (40).
        let jazz = try #require(ids.firstIndex(of: "builtin:jazz"))
        let nineties = try #require(ids.firstIndex(of: "builtin:nineties"))
        let pop = try #require(ids.firstIndex(of: "builtin:pop"))
        let rock = try #require(ids.firstIndex(of: "builtin:rock"))
        #expect(jazz < nineties && nineties < pop && pop < rock)
        // Everything was added at once: "newly added" is the whole library again.
        #expect(!ids.contains("builtin:newlyAdded"))
        // No history yet: "long unplayed" stays dark; no eighties songs at all.
        #expect(!ids.contains("builtin:longUnplayed"))
        #expect(!ids.contains("builtin:eighties"))
        #expect(!ids.contains("builtin:resume"))
        #expect(Set(ids).count == ids.count)

        var big: [ListeningTestSong] = []
        for (offset, genre) in ["Jazz", "Pop", "Rock", "Electronic", "Classical", "Folk", "Rap", "Ambient", "Soundtrack"].enumerated() {
            for index in 0..<30 {
                big.append(ListeningTestSong(id: "\(genre)\(index)", genre: genre, year: 1980 + offset * 4, duration: 200))
            }
        }
        let crowded = ListeningIntentShelfPolicy.row(
            availability: try availability(big), configuration: .init(), resumeSongCount: 5
        )
        #expect(crowded.count == ListeningIntentShelfPolicy.rowLimit)
    }

    @Test("Pins come right after the first card in the listener's order; hidden intents never show")
    func pinsAndHidden() throws {
        var configuration = ListeningIntentShelfConfiguration()
        configuration.setPinned(true, intentID: "builtin:rock")
        configuration.setPinned(true, intentID: "builtin:pop")
        configuration.setPinned(true, intentID: ListeningIntent.smartPlaylistIntentID("road"))
        configuration.setPinned(true, intentID: ListeningIntent.smartPlaylistIntentID("deleted"))
        configuration.setHidden(true, intentID: "builtin:jazz")
        let row = ListeningIntentShelfPolicy.row(
            availability: try availability(),
            configuration: configuration,
            resumeSongCount: nil,
            smartPlaylists: [ListeningIntent.smartPlaylistIntentID("road"): 14]
        )
        #expect(Array(row.map(\.id).prefix(4)) == ["builtin:anything", "builtin:rock", "builtin:pop", "smart:road"])
        #expect(row[1].role == .pinned && row[1].isPinned)
        #expect(row[3].intent.source == .smartPlaylist(id: "road"))
        #expect(row[3].songCount == 14)
        #expect(!row.contains { $0.id == "builtin:jazz" })
        #expect(!row.contains { $0.id == "smart:deleted" })
        #expect(Set(row.map(\.id)).count == row.count)
    }

    @Test("A pinned intent with no songs is left out; a pinned one below the lighting threshold still shows")
    func pinnedThreshold() throws {
        var songs = library
        for index in 0..<3 { songs.append(ListeningTestSong(id: "c\(index)", genre: "Classical")) }
        var configuration = ListeningIntentShelfConfiguration()
        configuration.setPinned(true, intentID: "builtin:classical")
        configuration.setPinned(true, intentID: "builtin:eighties")
        let row = ListeningIntentShelfPolicy.row(
            availability: try availability(songs), configuration: configuration, resumeSongCount: nil
        )
        #expect(row.contains { $0.id == "builtin:classical" && $0.songCount == 3 })
        #expect(!row.contains { $0.id == "builtin:eighties" })
    }

    @Test("No shelf without enough music or something to resume")
    func emptyShelf() throws {
        let tiny = (0..<5).map { ListeningTestSong(id: "s\($0)", genre: "Pop") }
        #expect(ListeningIntentShelfPolicy.row(
            availability: try availability(tiny), configuration: .init(), resumeSongCount: nil
        ).isEmpty)
        #expect(ListeningIntentShelfPolicy.row(
            availability: nil, configuration: .init(), resumeSongCount: nil
        ).isEmpty)
        // Before lighting is computed, a resumable queue still gets its card.
        let resumeOnly = ListeningIntentShelfPolicy.row(
            availability: nil, configuration: .init(), resumeSongCount: 8
        )
        #expect(resumeOnly.map(\.id) == ["builtin:resume"])
    }

    @Test("The page groups every built-in, pins first, and marks hidden and dark ones")
    func page() throws {
        var configuration = ListeningIntentShelfConfiguration()
        configuration.setPinned(true, intentID: "builtin:pop")
        configuration.setPinned(true, intentID: ListeningIntent.smartPlaylistIntentID("road"))
        configuration.setHidden(true, intentID: "builtin:rock")
        let sections = ListeningIntentShelfPolicy.page(
            availability: try availability(),
            configuration: configuration,
            smartPlaylists: [ListeningIntent.smartPlaylistIntentID("road"): 0]
        )
        #expect(sections.map(\.kind) == [.pinned, .genre, .era, .mood, .habit])
        #expect(sections[0].items.map(\.id) == ["builtin:pop", "smart:road"])
        #expect(sections[0].items[1].isLit == false)
        let genres = sections[1].items
        #expect(!genres.contains { $0.id == "builtin:pop" })
        #expect(genres.first { $0.id == "builtin:rock" }?.isHidden == true)
        #expect(genres.first { $0.id == "builtin:classical" }?.isLit == false)
        #expect(genres.first { $0.id == "builtin:jazz" }?.isLit == true)
        let all = sections.flatMap(\.items).map(\.id)
        #expect(Set(all).count == all.count)
        #expect(!all.contains("builtin:resume"))
        #expect(all.count == ListeningIntentShelfPolicy.builtInCatalog.count + 1)
        #expect(sections[1].titleKey == "listening_intent_group_genre")
    }

    @Test("Pinning, hiding and reordering keep the configuration consistent and survive a round trip")
    func configuration() {
        var configuration = ListeningIntentShelfConfiguration()
        configuration.setHidden(true, intentID: "builtin:jazz")
        configuration.setPinned(true, intentID: "builtin:jazz")
        #expect(configuration.isPinned("builtin:jazz") && !configuration.isHidden("builtin:jazz"))
        configuration.setPinned(true, intentID: "builtin:pop")
        configuration.setPinned(true, intentID: "builtin:rock")
        configuration.movePinned("builtin:rock", by: -5)
        #expect(configuration.pinnedIDs == ["builtin:rock", "builtin:jazz", "builtin:pop"])
        configuration.movePinned("builtin:rock", onto: "builtin:pop")
        #expect(configuration.pinnedIDs == ["builtin:jazz", "builtin:pop", "builtin:rock"])
        configuration.setHidden(true, intentID: "builtin:pop")
        #expect(configuration.pinnedIDs == ["builtin:jazz", "builtin:rock"])
        #expect(configuration.hiddenIDs == ["builtin:pop"])

        // A smart playlist only exists as a pin: hiding it removes it, nothing is remembered.
        let road = ListeningIntent.smartPlaylistIntentID("road")
        configuration.setPinned(true, intentID: road)
        #expect(configuration.pinnedSmartPlaylistIDs == ["road"])
        configuration.setHidden(true, intentID: road)
        #expect(!configuration.isPinned(road) && !configuration.isHidden(road))

        configuration.setPinned(true, intentID: road)
        configuration.setPinned(true, intentID: ListeningIntent.smartPlaylistIntentID("gone"))
        let pruned = configuration.pruneSmartPlaylists(keeping: ["road"])
        let prunedAgain = configuration.pruneSmartPlaylists(keeping: ["road"])
        #expect(pruned && !prunedAgain)
        #expect(configuration.pinnedSmartPlaylistIDs == ["road"])

        let decoded = ListeningIntentShelfConfiguration.decode(configuration.encoded())
        #expect(decoded == configuration)
        #expect(ListeningIntentShelfConfiguration.decode("") == ListeningIntentShelfConfiguration())
        #expect(ListeningIntentShelfConfiguration.decode("{not json") == ListeningIntentShelfConfiguration())
        let duplicated = ListeningIntentShelfConfiguration.decode(
            #"{"pinnedIDs":["a","a","b"],"hiddenIDs":["b","c","c"]}"#
        )
        #expect(duplicated.pinnedIDs == ["a", "b"])
        #expect(duplicated.hiddenIDs == ["c"])
        #expect(ListeningIntent.smartPlaylistID(fromIntentID: "smart:") == nil)
        #expect(ListeningIntent.smartPlaylistID(fromIntentID: "builtin:pop") == nil)
    }

    @Test("Smart playlist samples are bounded, unique and seed-stable")
    func sample() {
        let ids = (0..<300).map { "s\($0)" }
        let first = ListeningIntentShelfPolicy.sample(ids, limit: 50, seed: 7)
        #expect(first.count == 50)
        #expect(Set(first).count == 50)
        #expect(first == ListeningIntentShelfPolicy.sample(ids, limit: 50, seed: 7))
        #expect(first != ListeningIntentShelfPolicy.sample(ids, limit: 50, seed: 8))
        #expect(Set(ListeningIntentShelfPolicy.sample(Array(ids.prefix(10)), limit: 50, seed: 1)) == Set(ids.prefix(10)))
        #expect(ListeningIntentShelfPolicy.sample([], limit: 50, seed: 1).isEmpty)
    }

    @Test("Show songs lists matches in library order, bounded, with the full count")
    func matchingSongs() throws {
        let result = try #require(ListeningIntentEngine.matchingSongIDs(
            for: .builtIn(.rock), songs: library, history: .empty(now: now), limit: 10
        ))
        #expect(result.total == 40)
        #expect(result.ids == (0..<10).map { "r\($0)" })
        let resume = try #require(ListeningIntentEngine.matchingSongIDs(
            for: .builtIn(.resume), songs: library, history: .empty(now: now), limit: 10
        ))
        #expect(resume.total == 0)
        #expect(ListeningIntentEngine.matchingSongIDs(
            for: .builtIn(.pop), songs: library, history: .empty(now: now), limit: 10, isCancelled: { true }
        ) == nil)
    }

    @Test("The spread-out grid lists every lit intent once, the ten-card row included")
    func unboundedRow() throws {
        var big: [ListeningTestSong] = []
        for (offset, genre) in ["Jazz", "Pop", "Rock", "Electronic", "Classical", "Folk", "Rap", "Ambient", "Soundtrack"].enumerated() {
            for index in 0..<30 {
                big.append(ListeningTestSong(id: "\(genre)\(index)", genre: genre, year: 1980 + offset * 4, duration: 200))
            }
        }
        let lit = try availability(big)
        var configuration = ListeningIntentShelfConfiguration()
        configuration.setHidden(true, intentID: "builtin:jazz")
        let row = ListeningIntentShelfPolicy.row(availability: lit, configuration: configuration, resumeSongCount: 5)
        let all = ListeningIntentShelfPolicy.row(
            availability: lit, configuration: configuration, resumeSongCount: 5, limit: .max
        )
        #expect(row.count == ListeningIntentShelfPolicy.rowLimit)
        #expect(all.count > row.count)
        #expect(Array(all.prefix(row.count)) == row)
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(!all.contains { $0.id == "builtin:jazz" })
        #expect(all.dropFirst().allSatisfy { lit.isLit($0.intent) })
    }

    @Test("Grid columns follow the width: two on a phone, more on wider screens, within bounds")
    func gridColumns() {
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 350, spacing: 8) == 2)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 390, spacing: 8) == 2)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 728, spacing: 8) == 4)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 804, spacing: 8) == 5)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 1_400, spacing: 8) == 6)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 200, spacing: 8) == 2)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 0, spacing: 8) == 2)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: .nan, spacing: 8) == 2)
    }

    @Test("A column pick applies where the grid would get two columns, and gives way when it does not fit")
    func pickedColumns() {
        // Phones held upright: 335–400 wide after the margins.
        for width in [335.0, 353, 400] {
            for picked in 1...4 {
                #expect(ListeningIntentShelfPolicy.gridColumns(width: width, spacing: 8, narrowColumns: picked) == picked)
            }
        }
        // Out-of-range picks are clamped.
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 353, spacing: 8, narrowColumns: 9) == 4)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 353, spacing: 8, narrowColumns: 0) == 1)
        // A zoomed-in small phone (280 wide) has room for three columns of at least 72.
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 280, spacing: 8, narrowColumns: 4) == 3)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 280, spacing: 8, narrowColumns: 2) == 2)
        // Wider grids keep following the width.
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 728, spacing: 8, narrowColumns: 1) == 4)
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 1_400, spacing: 8, narrowColumns: 3) == 6)
        // Before the width is known the pick stands.
        #expect(ListeningIntentShelfPolicy.gridColumns(width: 0, spacing: 8, narrowColumns: 3) == 3)

        #expect(ListeningIntentShelfPolicy.followsPickedColumns(width: 353, spacing: 8))
        #expect(ListeningIntentShelfPolicy.followsPickedColumns(width: 0, spacing: 8))
        #expect(!ListeningIntentShelfPolicy.followsPickedColumns(width: 728, spacing: 8))
    }

    @Test("The collapsed grid rounds the chosen count up to whole rows and never invents tiles")
    func collapsedGrid() {
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 2, available: 21) == 6)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 5, columns: 2, available: 21) == 6)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 4, available: 21) == 8)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 4, available: 7) == 7)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 0, columns: 2, available: 21) == 2)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 0, available: 21) == 6)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 2, available: 0) == 0)
    }

    @Test("The lead card goes across the row on a phone and becomes a two-by-two block on wider grids")
    func leadPlacement() {
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 2, otherTiles: 20) == .fullRow)
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 3, otherTiles: 20) == .block)
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 4, otherTiles: 4) == .block)
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 6, otherTiles: 8) == .block)
        // Not enough tiles to fill both rows beside the block: across the row as before.
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 4, otherTiles: 3) == .fullRow)
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 6, otherTiles: 7) == .fullRow)
        #expect(ListeningIntentShelfPolicy.leadPlacement(columns: 0, otherTiles: 20) == .fullRow)
        #expect(ListeningIntentShelfPolicy.tilesBesideLeadBlock(columns: 2) == 0)
        #expect(ListeningIntentShelfPolicy.tilesBesideLeadBlock(columns: 5) == 6)
    }

    @Test("Collapsed counts next to the lead: a row's worth across, the slots beside a block first")
    func collapsedGridBesideLead() {
        // Phone: the lead takes a row of two, four tiles below.
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 2, available: 21, lead: .fullRow) == 4)
        // Same as before the block existed when the lead goes across.
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 4, available: 21, lead: .fullRow) == 4)
        // The default six fill exactly the two rows beside the block, whatever the width.
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 3, available: 21, lead: .block) == 2)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 4, available: 21, lead: .block) == 4)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 6, available: 21, lead: .block) == 8)
        // More than fits beside it: whole rows below.
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 12, columns: 4, available: 21, lead: .block) == 8)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 13, columns: 4, available: 21, lead: .block) == 12)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 13, columns: 4, available: 9, lead: .block) == 9)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 4, available: 0, lead: .block) == 0)
        #expect(ListeningIntentShelfPolicy.collapsedGridCount(limit: 6, columns: 4, available: 21, lead: nil) == 8)
    }

    @Test("Grid frames: the block spans two columns and two rows, tiles fill beside it, then rows below")
    func gridFramesWithBlock() {
        // 4 columns of 150 with 8 between: 624 wide.
        let result = ListeningIntentShelfPolicy.gridFrames(
            width: 624, columns: 4, spacing: 8, lead: .block, tileCount: 7,
            leadHeight: { _ in 100 }, tileHeight: { _, _ in 64 }
        )
        let frames = result.frames
        #expect(frames.count == 8)
        #expect(frames[0] == ListeningIntentGridFrame(x: 0, y: 0, width: 308, height: 136))
        #expect(frames[1] == ListeningIntentGridFrame(x: 316, y: 0, width: 150, height: 64))
        #expect(frames[2] == ListeningIntentGridFrame(x: 474, y: 0, width: 150, height: 64))
        #expect(frames[3] == ListeningIntentGridFrame(x: 316, y: 72, width: 150, height: 64))
        #expect(frames[4] == ListeningIntentGridFrame(x: 474, y: 72, width: 150, height: 64))
        #expect(frames[5] == ListeningIntentGridFrame(x: 0, y: 144, width: 150, height: 64))
        #expect(frames[7] == ListeningIntentGridFrame(x: 316, y: 144, width: 150, height: 64))
        #expect(result.height == 208)
    }

    @Test("A lead block taller than the rows beside it pushes the rows below down")
    func gridFramesTallLead() {
        let result = ListeningIntentShelfPolicy.gridFrames(
            width: 466, columns: 3, spacing: 8, lead: .block, tileCount: 3,
            leadHeight: { _ in 160 }, tileHeight: { _, _ in 64 }
        )
        #expect(result.frames[0].height == 160)
        #expect(result.frames[3].y == 168)
        #expect(result.height == 232)
    }

    @Test("Grid frames: across the row, or no lead at all, rows as tall as their tallest tile")
    func gridFramesAcross() {
        let across = ListeningIntentShelfPolicy.gridFrames(
            width: 358, columns: 2, spacing: 8, lead: .fullRow, tileCount: 3,
            leadHeight: { width in width > 300 ? 78 : 200 }, tileHeight: { index, _ in index == 1 ? 80 : 64 }
        )
        #expect(across.frames[0] == ListeningIntentGridFrame(x: 0, y: 0, width: 358, height: 78))
        #expect(across.frames[1] == ListeningIntentGridFrame(x: 0, y: 86, width: 175, height: 80))
        #expect(across.frames[2] == ListeningIntentGridFrame(x: 183, y: 86, width: 175, height: 80))
        #expect(across.frames[3] == ListeningIntentGridFrame(x: 0, y: 174, width: 175, height: 64))
        #expect(across.height == 238)

        let bare = ListeningIntentShelfPolicy.gridFrames(
            width: 358, columns: 2, spacing: 8, lead: nil, tileCount: 0,
            leadHeight: { _ in 78 }, tileHeight: { _, _ in 64 }
        )
        #expect(bare.frames.isEmpty)
        #expect(bare.height == 0)
    }

    @Test("Nearly whole-library (>=90%) unpinned intents are filtered out while pinned intents remain")
    func filtersNearlyWholeLibrarySuggestions() throws {
        var songs: [ListeningTestSong] = []
        for index in 0..<92 { songs.append(ListeningTestSong(id: "p\(index)", genre: "Pop", year: 2020)) }
        for index in 0..<8 { songs.append(ListeningTestSong(id: "r\(index)", genre: "Rock", year: 2020)) }
        let avail = try availability(songs)
        let row = ListeningIntentShelfPolicy.row(availability: avail, configuration: .init(), resumeSongCount: nil)
        #expect(!row.contains { $0.id == "builtin:pop" })
        var pinned = ListeningIntentShelfConfiguration()
        pinned.setPinned(true, intentID: "builtin:pop")
        let pinnedRow = ListeningIntentShelfPolicy.row(availability: avail, configuration: pinned, resumeSongCount: nil)
        #expect(pinnedRow.contains { $0.id == "builtin:pop" })
    }
}
