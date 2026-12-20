import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// 歌单页「隐藏」的共用状态(#589):从 UserDefaults 读、写回单独的键,别处写了(歌单页改分组、iCloud 拉下来)跟着变,
/// 写的时候清掉已经解散的分组的引用;侧栏、首页、车机按它去掉藏起来的歌单。
@MainActor
final class PlaylistHiddenStateTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "PlaylistHiddenStateTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try await super.tearDown()
    }

    private func makeGrouping(_ name: String, members: [String]) throws -> (PlaylistGrouping, String) {
        var grouping = PlaylistGrouping()
        let created = grouping.create(name: name)
        let id = try XCTUnwrap(created)
        grouping.move(members, to: id)
        return (grouping, id)
    }

    func testHidingWritesItsOwnKeyAndUnhidingEverythingRemovesIt() {
        let state = PlaylistHiddenState(defaults: defaults)
        XCTAssertTrue(state.visibility.isEmpty)
        let revision = state.revision

        state.setHidden(true, ["playlist:b", "smart:a"])
        XCTAssertEqual(defaults.string(forKey: PlaylistVisibility.storageKey), #"["playlist:b","smart:a"]"#)
        XCTAssertEqual(state.revision, revision + 1)
        XCTAssertTrue(state.isHidden("playlist:b"))
        XCTAssertNil(defaults.object(forKey: PlaylistGrouping.storageKey), "the groups stay untouched")

        state.setHidden(true, ["playlist:b"])
        XCTAssertEqual(state.revision, revision + 1, "nothing changed, nothing written")

        state.setHidden(false, ["playlist:b", "smart:a"])
        XCTAssertNil(defaults.object(forKey: PlaylistVisibility.storageKey))
        XCTAssertFalse(state.isHidden("playlist:b"))
        XCTAssertEqual(state.revision, revision + 2)
    }

    func testListsLeaveOutPlaylistsHiddenOnTheirOwnOrThroughTheirGroup() throws {
        let (grouping, groupID) = try makeGrouping("通勤", members: ["playlist:in-group", "smart:rules"])
        defaults.set(grouping.encoded(), forKey: PlaylistGrouping.storageKey)
        let state = PlaylistHiddenState(defaults: defaults)
        state.setHidden(true, [PlaylistVisibility.groupReference(id: groupID), "playlist:alone"])

        let playlists = ["in-group", "alone", "shown"].map { Playlist(id: $0, name: $0) }
        XCTAssertEqual(state.visible(playlists).map(\.id), ["shown"])
        let smart = [SmartPlaylist(id: "rules", name: "rules"), SmartPlaylist(id: "ai", name: "ai", kind: .ai)]
        XCTAssertEqual(state.visible(smart).map(\.id), ["ai"])
    }

    /// 变更通知在写的那条线程上送达;等一小会儿,不靠它一定同步。
    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testFollowsWritesMadeElsewhere() async throws {
        let state = PlaylistHiddenState(defaults: defaults)
        let revision = state.revision

        // iCloud 拉下来、扫码直传写进来的那一份。
        defaults.set(#"["playlist:from-cloud"]"#, forKey: PlaylistVisibility.storageKey)
        await eventually { state.isHidden("playlist:from-cloud") }
        XCTAssertEqual(state.revision, revision + 1)

        // 歌单页把歌单移进一个分组,再把分组藏起来。
        let (grouping, groupID) = try makeGrouping("学习", members: ["playlist:moved"])
        defaults.set(grouping.encoded(), forKey: PlaylistGrouping.storageKey)
        await eventually { state.grouping == grouping }
        state.setHidden(true, [PlaylistVisibility.groupReference(id: groupID)])
        XCTAssertTrue(state.isHidden("playlist:moved"))

        // 别的键变了不算。
        let before = state.revision
        defaults.set(true, forKey: "unrelated")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(state.revision, before)

        // 读不出来的当作什么都没藏。
        defaults.set("not json", forKey: PlaylistVisibility.storageKey)
        await eventually { state.visibility.isEmpty }
    }

    func testWritingDropsGroupsThatWereDissolvedButKeepsPlaylistsThisDeviceDoesNotHave() throws {
        let made = try makeGrouping("通勤", members: ["playlist:a"])
        var grouping = made.0
        let groupID = made.1
        defaults.set(grouping.encoded(), forKey: PlaylistGrouping.storageKey)
        let state = PlaylistHiddenState(defaults: defaults)
        state.setHidden(true, [PlaylistVisibility.groupReference(id: groupID), "playlist:elsewhere"])

        grouping.dissolve(id: groupID)
        defaults.set(grouping.encoded(), forKey: PlaylistGrouping.storageKey)
        state.setHidden(true, ["smart:new"])
        XCTAssertEqual(state.visibility.hiddenReferences, ["playlist:elsewhere", "smart:new"])
    }

    /// 分组那一份还没到这台设备(新装、还没同步过来)时,分组的引用照样留着。
    func testNothingIsPrunedBeforeThisDeviceHasAnyGroups() {
        defaults.set(#"["group:from-another-device"]"#, forKey: PlaylistVisibility.storageKey)
        let state = PlaylistHiddenState(defaults: defaults)
        state.setHidden(true, ["playlist:a"])
        XCTAssertEqual(state.visibility.hiddenReferences, ["group:from-another-device", "playlist:a"])
    }

    func testHiddenAccessStartsLockedRequiresVerificationAndLocksAgain() async {
        let shouldApprove = OSAllocatedUnfairLock(initialState: false)
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let state = PlaylistHiddenState(defaults: defaults) { reason in
            calls.withLock { $0.append(reason) }
            return shouldApprove.withLock { $0 }
        }

        XCTAssertFalse(state.isHiddenAccessUnlocked)
        XCTAssertFalse(state.isAuthenticatingHiddenAccess)

        let denied = await state.authenticateHiddenAccess(reason: "verify-1")
        XCTAssertFalse(denied)
        XCTAssertFalse(state.isHiddenAccessUnlocked)
        XCTAssertEqual(calls.withLock { $0 }, ["verify-1"])

        shouldApprove.withLock { $0 = true }
        let approved = await state.authenticateHiddenAccess(reason: "verify-2")
        XCTAssertTrue(approved)
        XCTAssertTrue(state.isHiddenAccessUnlocked)
        XCTAssertFalse(state.isAuthenticatingHiddenAccess)
        XCTAssertEqual(calls.withLock { $0 }, ["verify-1", "verify-2"])

        let alreadyUnlocked = await state.authenticateHiddenAccess(reason: "verify-3")
        XCTAssertTrue(alreadyUnlocked)
        XCTAssertEqual(calls.withLock { $0.count }, 2)

        state.lockHiddenAccess()
        XCTAssertFalse(state.isHiddenAccessUnlocked)

        let reauthenticated = await state.authenticateHiddenAccess(reason: "verify-4")
        XCTAssertTrue(reauthenticated)
        XCTAssertTrue(state.isHiddenAccessUnlocked)
        XCTAssertEqual(calls.withLock { $0.count }, 3)
    }

    func testHiddenDetailVerificationDoesNotUnlockHiddenListGlobally() async {
        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let state = PlaylistHiddenState(defaults: defaults) { _ in
            callCount.withLock { $0 += 1 }
            return true
        }

        let detailApproved = await state.authenticateHiddenDetail(reason: "detail")
        XCTAssertTrue(detailApproved)
        XCTAssertFalse(state.isHiddenAccessUnlocked)
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        let listApproved = await state.authenticateHiddenAccess(reason: "list")
        XCTAssertTrue(listApproved)
        XCTAssertTrue(state.isHiddenAccessUnlocked)
        XCTAssertEqual(callCount.withLock { $0 }, 2)

        let skippedWhenListUnlocked = await state.authenticateHiddenDetail(reason: "detail-2")
        XCTAssertTrue(skippedWhenListUnlocked)
        XCTAssertEqual(callCount.withLock { $0 }, 2)
    }

    func testConcurrentHiddenAuthenticationRequestsAreDeduplicated() async {
        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let pendingContinuation = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let state = PlaylistHiddenState(defaults: defaults) { _ in
            callCount.withLock { $0 += 1 }
            return await withCheckedContinuation { continuation in
                pendingContinuation.withLock { $0 = continuation }
            }
        }

        let firstTask = Task { @MainActor in
            await state.authenticateHiddenAccess(reason: "first")
        }
        await eventually { state.isAuthenticatingHiddenAccess && pendingContinuation.withLock { $0 != nil } }

        let secondResult = await state.authenticateHiddenAccess(reason: "second")
        XCTAssertFalse(secondResult)
        XCTAssertEqual(callCount.withLock { $0 }, 1)

        pendingContinuation.withLock { $0?.resume(returning: true); $0 = nil }
        let firstResult = await firstTask.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(state.isHiddenAccessUnlocked)
        XCTAssertFalse(state.isAuthenticatingHiddenAccess)
    }

    /// 设置里的「锁定已隐藏的歌单」:默认打开;关掉前要验证本人,没过不改;关着时查看不再验证;
    /// 打开不用验证并马上锁上;存在这台设备自己的键里。
    func testTurningOffTheLockNeedsVerificationAndTurningItOnLocksAgain() async {
        let approve = OSAllocatedUnfairLock(initialState: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let state = PlaylistHiddenState(defaults: defaults) { _ in
            calls.withLock { $0 += 1 }
            return approve.withLock { $0 }
        }
        XCTAssertTrue(state.requiresAuthentication)
        state.setHidden(true, ["playlist:a"])
        XCTAssertTrue(state.isProtected("playlist:a"))
        XCTAssertFalse(state.isProtected("playlist:b"))

        let denied = await state.setRequiresAuthentication(false)
        XCTAssertFalse(denied)
        XCTAssertTrue(state.requiresAuthentication)
        XCTAssertFalse(state.isAuthenticatingHiddenAccess)
        XCTAssertNil(defaults.object(forKey: PlaylistHiddenState.requiresAuthenticationKey))

        approve.withLock { $0 = true }
        let turnedOff = await state.setRequiresAuthentication(false)
        XCTAssertTrue(turnedOff)
        XCTAssertFalse(state.requiresAuthentication)
        XCTAssertTrue(state.hiddenContentAccessible)
        XCTAssertFalse(state.isProtected("playlist:a"))
        XCTAssertEqual(defaults.object(forKey: PlaylistHiddenState.requiresAuthenticationKey) as? Bool, false)
        XCTAssertEqual(calls.withLock { $0 }, 2)

        let opened = await state.authenticateHiddenAccess(reason: "list")
        let openedDetail = await state.authenticateHiddenDetail(reason: "detail")
        XCTAssertTrue(opened)
        XCTAssertTrue(openedDetail)
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertFalse(PlaylistHiddenState(defaults: defaults) { _ in true }.requiresAuthentication)

        let turnedOn = await state.setRequiresAuthentication(true)
        XCTAssertTrue(turnedOn)
        XCTAssertTrue(state.requiresAuthentication)
        XCTAssertFalse(state.hiddenContentAccessible)
        XCTAssertTrue(state.isProtected("playlist:a"))
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }
}
