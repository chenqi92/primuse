import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class ScrapeManualMetadataTests: XCTestCase {
    private func makeSong(
        id: String = UUID().uuidString,
        title: String = "Track 01",
        artist: String? = nil,
        album: String? = nil,
        albumArtist: String? = nil,
        genre: String? = nil,
        year: Int? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        sourceID: String = "test-source"
    ) -> Song {
        Song(
            id: id,
            title: title,
            albumTitle: album,
            artistName: artist,
            albumArtistName: albumArtist,
            trackNumber: trackNumber,
            discNumber: discNumber,
            duration: 195,
            fileFormat: .flac,
            filePath: "/Music/Track 01.flac",
            sourceID: sourceID,
            genre: genre,
            year: year
        )
    }

    private func makeDraft(
        song: Song,
        catalog: ScrapeReviewCatalog = ScrapeReviewCatalog(),
        parts: ScrapeParts = .all,
        settings: ScraperSettings = ScraperSettings()
    ) -> ScrapeReviewDraft {
        ScrapeReviewDraft(
            song: song,
            catalog: catalog,
            request: settings.reviewFields(for: song, parts: parts),
            defaults: settings.reviewDefaults(for: song, parts: parts)
        )
    }

    func testManualOnlyDraftAllowsEditingWithZeroResultsAndNoEnabledProvider() {
        let original = makeSong(title: "Untitled Demo")
        let noProviders = ScraperSettings(sources: [])
        XCTAssertEqual(noProviders.userRequestedSourceCount(for: .all), 0)

        var draft = ScrapeReviewDraft.manualOnly(song: original, settings: noProviders, parts: .all)
        XCTAssertTrue(draft.fields.isEmpty)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertFalse(draft.isEdited)

        var form = ScrapeManualMetadataForm(draft: draft)
        XCTAssertEqual(form.editableFields, ScrapeField.manualMetadataOrder)
        XCTAssertEqual(form.text(for: .title), "Untitled Demo")
        XCTAssertEqual(form.text(for: .artist), "")
        XCTAssertFalse(form.hasFormChanges)

        form.setText("Harbor Lights", for: .title)
        form.setText("North Quay", for: .artist)
        form.setText("Evening Tides", for: .album)
        form.setText("North Quay Collective", for: .albumArtist)
        form.setText("Chamber Folk", for: .genre)
        form.setText("2025", for: .year)
        form.setText("03", for: .track)
        form.setText("01", for: .disc)
        XCTAssertTrue(form.isValid)
        XCTAssertTrue(form.hasFormChanges)

        XCTAssertTrue(draft.applyManualEdits(from: form))
        XCTAssertTrue(draft.hasChanges)
        XCTAssertTrue(draft.isEdited)
        XCTAssertEqual(draft.activeManualFields, Set(ScrapeField.tags))
        XCTAssertEqual(draft.fields, [.title, .artist, .album, .albumArtist, .year, .track, .disc, .genre])

        let proposed = draft.proposedTags(on: original)
        XCTAssertEqual(proposed.title, "Harbor Lights")
        XCTAssertEqual(proposed.artist, "North Quay")
        XCTAssertEqual(proposed.albumTitle, "Evening Tides")
        XCTAssertEqual(proposed.albumArtist, "North Quay Collective")
        XCTAssertEqual(proposed.genre, "Chamber Folk")
        XCTAssertEqual(proposed.year, 2025)
        XCTAssertEqual(proposed.trackNumber, 3)
        XCTAssertEqual(proposed.discNumber, 1)
    }

    func testFormPrefillsEffectiveSelectionAndOnlyConvertsEditedFieldsToManual() {
        let original = makeSong(title: "Raw Title", artist: "Old Artist")
        var catalog = ScrapeReviewCatalog()
        catalog.addText("Scraped Title", field: .title, source: "Apple Music")
        catalog.recommended[.title] = "Scraped Title"
        catalog.addText("Scraped Artist", field: .artist, source: "MusicBrainz")
        catalog.recommended[.artist] = "Scraped Artist"
        var draft = makeDraft(song: original, catalog: catalog)

        var form = ScrapeManualMetadataForm(draft: draft)
        XCTAssertEqual(form.text(for: .title), "Scraped Title")
        XCTAssertEqual(form.text(for: .artist), "Scraped Artist")
        XCTAssertEqual(form.text(for: .album), "")
        XCTAssertFalse(form.hasFormChanges)

        // Fill only missing metadata without touching scraped title/artist.
        form.setText("Harbor Sessions", for: .album)
        form.setText("2024", for: .year)
        XCTAssertTrue(draft.applyManualEdits(from: form))

        XCTAssertEqual(draft.choice(for: .title)?.source, "Apple Music")
        XCTAssertEqual(draft.choice(for: .title)?.isManual, false)
        XCTAssertEqual(draft.choice(for: .artist)?.source, "MusicBrainz")
        XCTAssertEqual(draft.choice(for: .album)?.isManual, true)
        XCTAssertEqual(draft.choice(for: .year)?.isManual, true)
        XCTAssertEqual(draft.activeManualFields, [.album, .year])
    }

    func testValidationRejectsEmptyTitleAndInvalidNumericInputsAndNormalizesValidValues() {
        let original = makeSong(title: "Paper Lanterns", year: 2020, trackNumber: 2, discNumber: 1)
        var draft = ScrapeReviewDraft.manualOnly(song: original, settings: ScraperSettings())
        var form = ScrapeManualMetadataForm(draft: draft)

        form.setText("   ", for: .title)
        XCTAssertEqual(form.validationError(for: .title), .emptyTitle)
        XCTAssertFalse(form.isValid)
        XCTAssertFalse(draft.applyManualEdits(from: form))
        XCTAssertFalse(draft.hasChanges)

        form.setText("Paper Lanterns", for: .title)
        form.setText("202a", for: .year)
        form.setText("-3", for: .track)
        form.setText("1.5", for: .disc)
        XCTAssertEqual(form.validationError(for: .year), .invalidReleaseDate)
        XCTAssertEqual(form.validationError(for: .track), .invalidInteger)
        XCTAssertEqual(form.validationError(for: .disc), .invalidInteger)
        XCTAssertFalse(draft.applyManualEdits(from: form))

        form.setText("3000", for: .year)
        form.setText("0", for: .track)
        form.setText("1000", for: .disc)
        XCTAssertEqual(form.validationError(for: .year), .outOfRange(1000...2999))
        XCTAssertEqual(form.validationError(for: .track), .outOfRange(1...9999))
        XCTAssertEqual(form.validationError(for: .disc), .outOfRange(1...999))
        XCTAssertFalse(draft.applyManualEdits(from: form))

        // Full-width digits and leading zeros normalize cleanly.
        form.setText("２０２６", for: .year)
        form.setText("007", for: .track)
        form.setText("02", for: .disc)
        XCTAssertTrue(form.isValid)
        XCTAssertTrue(draft.applyManualEdits(from: form))
        let proposed = draft.proposedTags(on: original)
        XCTAssertEqual(proposed.year, 2026)
        XCTAssertEqual(proposed.trackNumber, 7)
        XCTAssertEqual(proposed.discNumber, 2)
    }

    func testEmptyOptionalInputsSafelyHandleMissingScrapedAndExistingFields() {
        let original = makeSong(title: "Copper Sky", artist: "Original Artist", genre: nil)
        var catalog = ScrapeReviewCatalog()
        catalog.addText("Scraped Genre", field: .genre, source: "Apple Music")
        catalog.recommended[.genre] = "Scraped Genre"
        var draft = makeDraft(song: original, catalog: catalog)

        // Clearing an optional field that had only the song's original value is not a deceptive no-op change.
        var noOpForm = ScrapeManualMetadataForm(draft: draft)
        noOpForm.setText("   ", for: .artist)
        XCTAssertTrue(noOpForm.isValid)
        XCTAssertFalse(noOpForm.hasFormChanges)
        XCTAssertFalse(draft.applyManualEdits(from: noOpForm))
        XCTAssertEqual(draft.proposedTags(on: original).artist, "Original Artist")

        // Clearing a scraped suggestion on a missing field deselects it and protects the decision.
        var clearScrapedForm = ScrapeManualMetadataForm(draft: draft)
        clearScrapedForm.setText("", for: .genre)
        XCTAssertTrue(clearScrapedForm.isValid)
        XCTAssertTrue(clearScrapedForm.hasFormChanges)
        XCTAssertTrue(draft.applyManualEdits(from: clearScrapedForm))
        XCTAssertNil(draft.selected[.genre])
        XCTAssertNil(draft.proposedTags(on: original).genre)
        XCTAssertTrue(draft.isEdited)
        XCTAssertTrue(draft.protectedManualFields.contains(.genre))
    }

    func testCancelRollsBackAndEditsAreReversibleInPreviewAndReset() {
        let original = makeSong(title: "Original", artist: "North Quay", year: 2019)
        var draft = ScrapeReviewDraft.manualOnly(song: original, settings: ScraperSettings())

        // Simulated Cancel: mutate form and discard without applying.
        var cancelledForm = ScrapeManualMetadataForm(draft: draft)
        cancelledForm.setText("Temporary Title", for: .title)
        cancelledForm.setText("2025", for: .year)
        XCTAssertTrue(cancelledForm.hasFormChanges)
        XCTAssertFalse(draft.hasChanges)
        XCTAssertFalse(draft.isEdited)

        // Apply edits, then verify preview reversibility.
        var editForm = ScrapeManualMetadataForm(draft: draft)
        editForm.setText("Fixed Title", for: .title)
        editForm.setText("2024", for: .year)
        XCTAssertTrue(draft.applyManualEdits(from: editForm))
        XCTAssertTrue(draft.hasChanges)
        XCTAssertTrue(draft.isEdited)

        // Toggle off in preview (reverts to Current), then re-enable via defaultOption (Candidate layout switch behavior).
        draft.select(nil, for: .year)
        XCTAssertEqual(draft.proposedTags(on: original).year, 2019)
        let fallback = draft.defaultOption(for: .year, preferringCandidate: nil)
        XCTAssertEqual(fallback?.id, ScrapeReviewDraft.manualOptionID(for: .year))
        draft.select(fallback?.id, for: .year)
        XCTAssertEqual(draft.proposedTags(on: original).year, 2024)

        // Reset inside form reverts all fields back to original when applied.
        var resetForm = ScrapeManualMetadataForm(draft: draft)
        XCTAssertTrue(resetForm.canResetToOriginal)
        resetForm.resetToOriginal()
        XCTAssertEqual(resetForm.text(for: .title), "Original")
        XCTAssertEqual(resetForm.text(for: .year), "2019")
        XCTAssertTrue(resetForm.hasFormChanges)
        XCTAssertTrue(draft.applyManualEdits(from: resetForm))
        XCTAssertFalse(draft.hasChanges)
        XCTAssertFalse(draft.isEdited)
        XCTAssertTrue(draft.activeManualFields.isEmpty)
        XCTAssertTrue(draft.fields.isEmpty)
    }

    func testManualMetadataEditsPreserveArtworkAndLyricsAndUpdateLyricsLookup() {
        let original = makeSong(title: "Old Title", artist: "Old Artist", album: "Old Album")
        var catalog = ScrapeReviewCatalog()
        let coverData = Data([0x89, 0x50, 0x4E, 0x47])
        catalog.add(.init(id: "cover-1", source: "Apple Music", value: .cover(.init(data: coverData))), for: .cover)
        catalog.recommended[.cover] = "cover-1"
        let lyrics = [LyricLine(timestamp: 1, text: "Lanterns over the quay")]
        catalog.addLyrics(lyrics, source: "LRCLIB")
        let lyricsID = catalog.options[.lyrics]?.first?.id
        catalog.recommended[.lyrics] = lyricsID

        var draft = makeDraft(song: original, catalog: catalog)
        XCTAssertEqual(draft.cover?.data, coverData)
        XCTAssertEqual(draft.lyrics?.first?.text, "Lanterns over the quay")

        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText("Corrected Title", for: .title)
        form.setText("Corrected Artist", for: .artist)
        form.setText("Corrected Album", for: .album)
        XCTAssertTrue(draft.applyManualEdits(from: form))

        XCTAssertEqual(draft.cover?.data, coverData)
        XCTAssertEqual(draft.lyrics?.first?.text, "Lanterns over the quay")
        XCTAssertEqual(draft.selected[.cover], "cover-1")
        XCTAssertEqual(draft.selected[.lyrics], lyricsID)
        XCTAssertEqual(draft.lyricsLookup.title, "Corrected Title")
        XCTAssertEqual(draft.lyricsLookup.artist, "Corrected Artist")
        XCTAssertEqual(draft.lyricsLookup.album, "Corrected Album")
    }

    func testStreamedAbsorbDetailMergeAndLaterCandidateSwitchProtectManualEdits() {
        let original = makeSong(title: "Original", artist: "Original Artist")
        let source = ScraperSourceConfig(id: "itunes", type: .itunes, isEnabled: true, priority: 0)
        let session = ScrapeReviewSession(
            manager: ScraperManager(),
            settings: ScraperSettings(sources: [source]),
            title: "Original",
            artist: "Original Artist"
        )
        let itemA = ScraperSearchItem(externalId: "a", source: .itunes, title: "Candidate A Title",
                                      artist: "Candidate A Artist", album: "Album A", year: 2020)
        let candidateA = ScrapeReviewCandidate(config: source, item: itemA, hasDetail: false)
        var initialCatalog = ScrapeReviewCatalog()
        initialCatalog.session = session
        initialCatalog.addText(itemA.title, field: .title, source: source.displayName, candidate: candidateA)
        initialCatalog.addText(itemA.artist, field: .artist, source: source.displayName, candidate: candidateA)
        initialCatalog.addText(itemA.album, field: .album, source: source.displayName, candidate: candidateA)
        initialCatalog.recommended[.title] = itemA.title
        initialCatalog.recommended[.album] = itemA.album

        var draft = makeDraft(song: original, catalog: initialCatalog)
        draft.applyCandidate(candidateA.id)

        // User manually overrides Title and clears Album back to original.
        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText("Manual Custom Title", for: .title)
        form.setText("", for: .album)
        form.setText("Manual Album Artist", for: .albumArtist)
        XCTAssertTrue(draft.applyManualEdits(from: form))
        XCTAssertTrue(draft.selectedCandidatesWithoutDetail.map(\.id) == [candidateA.id])

        // 1. Streamed snapshot arrives with new recommendations and a second candidate.
        let itemB = ScraperSearchItem(externalId: "b", source: .itunes, title: "Candidate B Title",
                                      artist: "Candidate B Artist", album: "Album B", year: 2023)
        let candidateB = ScrapeReviewCandidate(config: source, item: itemB, hasDetail: true)
        var streamed = ScrapeReviewCatalog()
        streamed.session = session
        streamed.addText(itemB.title, field: .title, source: source.displayName, candidate: candidateB)
        streamed.addText(itemB.artist, field: .artist, source: source.displayName, candidate: candidateB)
        streamed.addText(itemB.album, field: .album, source: source.displayName, candidate: candidateB)
        streamed.addText("2023", field: .year, source: source.displayName, candidate: candidateB)
        streamed.addText("Indie Folk", field: .genre, source: source.displayName, candidate: candidateB)
        streamed.recommended[.title] = itemB.title
        streamed.recommended[.album] = itemB.album
        streamed.recommended[.genre] = "Indie Folk"

        draft.absorb(streamed)
        XCTAssertEqual(draft.proposedTags(on: original).title, "Manual Custom Title")
        XCTAssertNil(draft.proposedTags(on: original).albumTitle)
        XCTAssertEqual(draft.proposedTags(on: original).albumArtist, "Manual Album Artist")
        XCTAssertEqual(draft.proposedTags(on: original).genre, "Indie Folk")

        // 2. Candidate A's detail merge arrives with conflicting albumArtist and new year.
        let detailedA = ScrapeReviewCandidate(config: source, item: itemA, hasDetail: true)
        var detailMerge = ScrapeReviewCatalog()
        detailMerge.addText("Scraped A Album Artist", field: .albumArtist, source: source.displayName, candidate: detailedA)
        detailMerge.addText("2020", field: .year, source: source.displayName, candidate: detailedA)

        draft.merge(detailMerge, from: session)
        XCTAssertEqual(draft.proposedTags(on: original).albumArtist, "Manual Album Artist")
        XCTAssertEqual(draft.proposedTags(on: original).year, 2020)

        // 3. User switches to Candidate B in Candidate List: scraped fields update, manual fields stay protected.
        draft.applyCandidate(candidateB.id)
        XCTAssertEqual(draft.proposedTags(on: original).title, "Manual Custom Title")
        XCTAssertNil(draft.proposedTags(on: original).albumTitle)
        XCTAssertEqual(draft.proposedTags(on: original).albumArtist, "Manual Album Artist")
        XCTAssertEqual(draft.proposedTags(on: original).artist, "Candidate B Artist")
        XCTAssertEqual(draft.proposedTags(on: original).year, 2023)

        // 4. Choices deduplicate matching text when a catalog option matches the manual text.
        var matching = ScrapeReviewCatalog()
        matching.addText("Manual Custom Title", field: .title, source: source.displayName)
        draft.merge(matching, from: session)
        let matchingChoices = draft.choices(for: .title).filter {
            if case .text(let value) = $0.value { return value == "Manual Custom Title" }
            return false
        }
        XCTAssertEqual(matchingChoices.count, 1)
        XCTAssertEqual(matchingChoices.first?.isManual, true)

        // 5. Explicitly choosing a scraped option replaces the manual selection and releases protection.
        draft.select(itemB.title, for: .title)
        XCTAssertEqual(draft.proposedTags(on: original).title, itemB.title)
        XCTAssertFalse(draft.protectedManualFields.contains(.title))
    }

    func testCueTrackExcludesAndRejectsAlbumIdentityFieldsInManualEdits() {
        var cue = makeSong(title: "Track 1", artist: "Album Artist", album: "CD Image", trackNumber: 1, discNumber: 1)
        cue.cueSheetPath = "/Music/album.cue"
        cue.cueStartTime = 0

        var draft = ScrapeReviewDraft.manualOnly(song: cue, settings: ScraperSettings())
        XCTAssertEqual(draft.editableMetadataFields, [.title, .genre, .year])

        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText("CUE Track Renamed", for: .title)
        form.setText("Ambient", for: .genre)
        form.setText("2022", for: .year)
        form.inputs[.album] = "Illegal Album Change"
        form.inputs[.artist] = "Illegal Artist Change"
        XCTAssertTrue(draft.applyManualEdits(from: form))

        let proposed = draft.proposedTags(on: cue)
        XCTAssertEqual(proposed.title, "CUE Track Renamed")
        XCTAssertEqual(proposed.genre, "Ambient")
        XCTAssertEqual(proposed.year, 2022)
        XCTAssertEqual(proposed.albumTitle, "CD Image")
        XCTAssertEqual(proposed.artist, "Album Artist")
    }

    func testYearOnlyMatchDoesNotEraseADayUnlessExplicitlyPicked() {
        var song = makeSong(year: 2024)
        song.releaseDateTag = 20240229
        let request = ScraperSettings().reviewFields(for: song, parts: .all)
        var catalog = ScrapeReviewCatalog()
        catalog.addText("2024", field: .year, source: "MusicBrainz")
        catalog.recommended[.year] = "2024"
        var draft = ScrapeReviewDraft(song: song, catalog: catalog, request: request, defaults: request)
        XCTAssertEqual(draft.proposedTags(on: song).releaseDateTag, 20240229)
        draft.select("2024", for: .year)
        XCTAssertNil(draft.proposedTags(on: song).releaseDateTag)
        XCTAssertEqual(draft.proposedTags(on: song).year, 2024)
    }

    func testSingleSongEditorKeepsOrReducesDatePrecisionOnlyWhenAsked() {
        var song = makeSong(year: 2024)
        song.releaseDateTag = 20240229
        for (date, expected) in [("20240229", "2024-02-29"), ("invalid", "2024-02-29"),
                                 ("2024-03", "2024-03"), ("2024", "2024"), ("2025-12-30", "2025-12-30")] {
            let edits = TagEditorView.metadataEdits(for: song, fileName: "", fields: [(.title, "New"), (.year, date)])
            let updated = BatchTagEditService.song(song, applying: edits)
            XCTAssertEqual(updated.releaseDateText, expected)
            XCTAssertEqual(updated.title, "New")
        }
    }

    func testReleaseDateKeepsPrecisionWhenSelectingReopeningOrCorrectingASong() {
        let original = makeSong(year: 2024)
        let detail = ScraperDetail(externalId: "1", source: .itunes, title: original.title,
                                   year: 2024, releaseDateTag: 20240229)
        XCTAssertEqual(ScrapeField.year.text(in: detail.reviewTags), "2024-02-29")
        XCTAssertEqual(ArtistReleaseDate.fromScraper(["year": 20240229])?.text, "2024-02-29")
        var draft = ScrapeReviewDraft.manualOnly(song: original, settings: ScraperSettings(sources: []))
        var form = ScrapeManualMetadataForm(draft: draft)
        for invalid in ["2023-02-29", "2024-13", "2024-04-31", "002024"] {
            form.setText(invalid, for: .year)
            XCTAssertEqual(form.validationError(for: .year), .invalidReleaseDate)
            XCTAssertFalse(draft.applyManualEdits(from: form))
        }
        for date in ["2024-02-29", "2024-02", "2024"] {
            form.setText(date, for: .year)
            XCTAssertTrue(draft.applyManualEdits(from: form))
            form = ScrapeManualMetadataForm(draft: draft)
            XCTAssertEqual(form.text(for: .year), date)
            var edited = original
            edited.applyScrapeFields(draft.proposedTags(on: original))
            XCTAssertEqual(edited.releaseDateText, date)
            XCTAssertEqual(TagMetadataWritebackField.changedFields(from: original, to: edited, includesCover: false),
                           date == "2024" ? [] : [.year])
        }
    }

    func testExplicitSavePersistsManualEditsThroughWritebackCenterWithoutWritingOnEdit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScrapeManualSave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"),
                                   deferredMaintenanceAllowed: { false })
        let sourcesStore = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources"))
        let appleSource = MusicSource(id: AppleMusicLibraryIdentity.sourceID, name: "Apple Music", type: .appleMusic)
        let sourceManager = SourceManager(sourcesProvider: { [appleSource] })

        let original = makeSong(
            id: "manual-save-song",
            title: "Original Title",
            artist: "Original Artist",
            year: 2024,
            sourceID: AppleMusicLibraryIdentity.sourceID
        )
        library.addSongs([original], affectedSourceIDs: [original.sourceID])

        var draft = ScrapeReviewDraft.manualOnly(song: original, settings: ScraperSettings(sources: []))
        var form = ScrapeManualMetadataForm(draft: draft)
        form.setText("Custom Saved Title", for: .title)
        form.setText("Custom Album", for: .album)
        form.setText("Custom Album Artist", for: .albumArtist)
        form.setText("2024-02-29", for: .year)
        form.setText("4", for: .track)
        form.setText("2", for: .disc)
        XCTAssertTrue(draft.applyManualEdits(from: form))

        // Applying edits to the draft must NEVER persist to the library before explicit Save.
        let beforeSave = try XCTUnwrap(library.storedSong(id: original.id))
        XCTAssertEqual(beforeSave.title, "Original Title")
        XCTAssertNil(beforeSave.albumTitle)
        XCTAssertNil(beforeSave.userMetadataEditedAt)

        // Explicit Save runs through ScrapeWritebackCenter with existing read-only source permissions.
        let savedExpectation = expectation(description: "Manual scrape writeback applied")
        var appliedSong: Song?
        ScrapeWritebackCenter.shared.startManual(.init(
            draft: draft,
            images: ScrapeReviewImages(),
            library: library,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            onApplied: { updated in
                appliedSong = updated
                savedExpectation.fulfill()
            }
        ))
        await fulfillment(of: [savedExpectation], timeout: 5)
        ScrapeWritebackCenter.shared.acknowledge()

        let stored = try XCTUnwrap(library.storedSong(id: original.id))
        XCTAssertEqual(appliedSong?.title, "Custom Saved Title")
        XCTAssertEqual(stored.title, "Custom Saved Title")
        XCTAssertEqual(stored.artistName, "Original Artist")
        XCTAssertEqual(stored.albumTitle, "Custom Album")
        XCTAssertEqual(stored.albumArtistName, "Custom Album Artist")
        XCTAssertEqual(stored.year, 2024)
        XCTAssertEqual(stored.releaseDateText, "2024-02-29")
        XCTAssertEqual(stored.trackNumber, 4)
        XCTAssertEqual(stored.discNumber, 2)
        XCTAssertNotNil(stored.userMetadataEditedAt)
    }
}
