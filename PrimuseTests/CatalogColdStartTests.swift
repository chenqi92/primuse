import Observation
import os

    // MARK: 发行类别算齐了没有

    /// 打开后头一次查明「本来就齐」:目录没变,只让问过「齐了没有」的地方再问一次。
    func testFindingReleaseCategoriesCompleteIsNotAContentChange() async throws {
        let events = try await eventsOfAColdOpen(categoriesComplete: true)
        XCTAssertEqual(events.confirmations, 1)
        XCTAssertEqual(events.invalidations, [], "nothing in the catalog changed")
    }

    /// 从没算齐补到算齐:专辑行真的变了,整个目录当成变了。
    func testCompletingReleaseCategoriesInvalidatesTheContent() async throws {
        let events = try await eventsOfAColdOpen(categoriesComplete: false)
        XCTAssertEqual(events.confirmations, 0)
        XCTAssertEqual(events.invalidations, ["release categories"])
    }

    private func eventsOfAColdOpen(categoriesComplete: Bool) async throws -> (confirmations: Int, invalidations: [String]) {
        let catalogURL = directory.appendingPathComponent("library-catalog.sqlite")
        do {
            let seed = try LibraryCatalog(path: catalogURL.path)
            defer { seed.close() }
            _ = try seed.apply(upserts: LibraryCatalogMirrorTests.makeSongs(40))
            try seed.setGroupingConfiguration(LibraryCatalogMirrorTests.defaultInputs.grouping)
            try seed.markAuthoritative(minimumSongsContentRevision: 1)
            if !categoriesComplete { try seed.simulateReleaseCategoryUpgradeForTesting() }
        }
        let events = OSAllocatedUnfairLock<(confirmations: Int, invalidations: [String])>(initialState: (0, []))
        let pending = LibraryPendingSongWrites()
        let mirror = LibraryCatalogMirror(
            environment: LibraryCatalogMirrorEnvironment(
                catalogURL: catalogURL, storeURL: directory.appendingPathComponent("library-songs.sqlite")
            ),
            pendingWrites: pending
        ) { event in
            switch event {
            case .releaseCategoriesConfirmed: events.withLock { $0.confirmations += 1 }
            case .invalidatedAll(let reason): events.withLock { $0.invalidations.append(reason) }
            default: break
            }
        }
        let catalog = try LibraryCatalog(path: catalogURL.path)
        XCTAssertFalse(mirror.releaseCategoriesComplete, "not known yet")
        mirror.configureAuthoritativeReady(catalog: catalog, ownerReady: true, pendingWrites: pending)
        for _ in 0..<1_000 where !mirror.releaseCategoriesComplete { try await Task.sleep(for: .milliseconds(10)) }
        await mirror.waitUntilIdle()
        XCTAssertTrue(mirror.releaseCategoriesComplete)
        await mirror.stop()
        await mirror.waitForLocalizedIndexVerificationForTesting()
        catalog.close()
        return events.withLock { $0 }
    }

    /// 「查明本来就齐」只叫醒问「齐了没有」的地方;跟着歌曲、专辑、整个目录走的(首页的文件夹索引)不动。攒着改动的时候也送得到。
    func testConfirmedCategoriesWakeOnlyWhoAskedAboutThem() throws {
        let revisions = LibraryCatalogRevisions()
        let relay = LibraryCatalogEventRelay(rowCache: LibraryRowCache(capacity: 8), revisions: revisions)
        relay.holdChangesUntilOwnerIsReady()
        let woken = OSAllocatedUnfairLock<[String]>(initialState: [])
        func watch(_ name: String, _ read: () -> Void) {
            withObservationTracking(read) { woken.withLock { $0.append(name) } }
        }
        watch("categories") { _ = revisions.releaseCategories }
        watch("everything") { _ = revisions.everything }
        watch("content") { _ = (revisions.songs, revisions.albums, revisions.artists, revisions.folders, revisions.catalogRevision) }

        relay.handle(.releaseCategoriesConfirmed)
        relay.drain()
        XCTAssertEqual(woken.withLock { $0 }, ["categories"])

        relay.ownerBecameReady()
        relay.handle(.invalidatedAll(reason: "release categories"))
        relay.drain()
        XCTAssertEqual(Set(woken.withLock { $0 }), ["categories", "everything", "content"])
    }

    /// 页面问的是 `LibraryCatalogHost.releaseCategoriesComplete`:两种「变成齐了」都让它再问一次。
    func testReadersAskAgainWhicheverWayCategoriesBecomeComplete() async throws {
        try await seedLibrary()
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory))
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        XCTAssertTrue(host.releaseCategoriesComplete)
        for (name, change) in [
            ("confirmed", { host.revisions.noteReleaseCategoriesConfirmed() }),
            ("completed", { host.revisions.apply(.everything()) }),
        ] {
            let asksAgain = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking { _ = host.releaseCategoriesComplete } onChange: { asksAgain.withLock { $0 = true } }
            change()
            XCTAssertTrue(asksAgain.withLock { $0 }, name)
        }
    }