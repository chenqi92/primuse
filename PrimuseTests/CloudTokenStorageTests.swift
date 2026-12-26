import Foundation
import PrimuseKit
import Security
import XCTest
@testable import Primuse

/// 一个网盘登录在钥匙串里可能有两条:只在这台设备上的本机项,和随 iCloud 钥匙串同步的那条
/// (`CloudTokenManager.storedItem`)。刷新令牌用一次就换,读错或写错一条,用着同一份登录的设备就有一台要重新登录。
@MainActor
final class CloudTokenStorageTests: XCTestCase {
    private typealias Tokens = CloudTokenManager.Tokens

    private let keychain = InMemoryCredentialKeychainStore()
    private let sourceID = "token-storage-" + UUID().uuidString
    private let syncSettings = [CloudSyncChannel.masterDefaultsKey, CloudSyncChannel.credentials.defaultsKey]
    private var previousSettings: [Any?] = []

    override func setUp() async throws {
        try await super.setUp()
        previousSettings = syncSettings.map { UserDefaults.standard.object(forKey: $0) }
        for key in syncSettings { UserDefaults.standard.set(true, forKey: key) }
    }

    override func tearDown() async throws {
        SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [])
        for (key, value) in zip(syncSettings, previousSettings) {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try await super.tearDown()
    }

    private func makeManager() -> CloudTokenManager {
        CloudTokenManager(
            sourceID: sourceID,
            onRefreshedTokensPersisted: { _, _ in },
            syncedTokensProvider: { _ in nil }
        )
    }

    private func pair(_ number: Int) -> Tokens {
        Tokens(accessToken: "access-\(number)", refreshToken: "refresh-\(number)")
    }

    /// 换一次令牌,并记下服务器收到的是哪个刷新令牌。
    private func refresh(_ manager: CloudTokenManager, to number: Int) async throws -> String? {
        let used = LastValue()
        let next = pair(number)
        _ = try await manager.refreshDeduped(.force) { current in
            await used.set(current.refreshToken)
            return next
        }
        return await used.value
    }

    private actor LastValue {
        private(set) var value: String?
        func set(_ value: String?) { self.value = value }
    }

    func testAPairThatDidNotReachICloudIsUsedAndTheNextRefreshBringsItBack() async throws {
        keychain.putTokens(pair(1), sourceID: sourceID, synchronizable: true)
        try await CredentialKeychain.withTestDriver(keychain.driver()) {
            keychain.failSynchronizableWrites = true
            var spent = try await refresh(makeManager(), to: 2)
            XCTAssertEqual(spent, "refresh-1")
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: true)?.refreshToken, "refresh-1", "iCloud 那条这次没写成")
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: false)?.refreshToken, "refresh-2")

            // iCloud 里还是已经用掉的那一对;本机这一对更新,读它。
            let current = await makeManager().getTokens()
            XCTAssertEqual(current?.refreshToken, "refresh-2")

            keychain.failSynchronizableWrites = false
            spent = try await refresh(makeManager(), to: 3)
            XCTAssertEqual(spent, "refresh-2", "刷新用的必须是最新的那个,旧的服务器已经不认")
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: true)?.refreshToken, "refresh-3")
            XCTAssertNil(keychain.tokens(sourceID, synchronizable: false))
        }
    }

    func testAnOldLocalLeftoverDoesNotReplaceTheICloudPair() async throws {
        keychain.putTokens(pair(1), sourceID: sourceID, synchronizable: false)
        keychain.putTokens(pair(2), sourceID: sourceID, synchronizable: true)
        try await CredentialKeychain.withTestDriver(keychain.driver()) {
            let current = await makeManager().getTokens()
            XCTAssertEqual(current?.refreshToken, "refresh-2")
            let spent = try await refresh(makeManager(), to: 3)
            XCTAssertEqual(spent, "refresh-2")
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: true)?.refreshToken, "refresh-3")
            XCTAssertNil(keychain.tokens(sourceID, synchronizable: false), "旧的那条顺手清掉")
        }
    }

    func testTheLocalLeftoverIsNotUsedWhileTheICloudPairIsOnlyLocked() async throws {
        keychain.putTokens(pair(1), sourceID: sourceID, synchronizable: false)
        keychain.putTokens(pair(2), sourceID: sourceID, synchronizable: true)
        keychain.synchronizableReadFailure = errSecInteractionNotAllowed
        await CredentialKeychain.withTestDriver(keychain.driver()) {
            guard case .temporarilyUnavailable = await makeManager().lookupTokens() else {
                return XCTFail("iCloud 那条只是暂时读不了,不能拿旧的顶上")
            }
        }
    }

    /// 在编辑页把一个网盘源的「通过 iCloud 同步」关掉:这台设备接着用原来的登录,别的设备也不掉线。
    func testSwitchingOffSyncForASourceKeepsEveryDeviceSignedIn() async throws {
        keychain.putTokens(pair(1), sourceID: sourceID, synchronizable: true)
        SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [sourceID])
        try await CredentialKeychain.withTestDriver(keychain.driver()) {
            let current = await makeManager().getTokens()
            XCTAssertEqual(current?.refreshToken, "refresh-1")
            let spent = try await refresh(makeManager(), to: 2)
            XCTAssertEqual(spent, "refresh-1")
            XCTAssertEqual(
                keychain.tokens(sourceID, synchronizable: true)?.refreshToken, "refresh-2",
                "登录还是共用的那一份:换来的新令牌不写回去,别的设备手里的就作废了"
            )
            XCTAssertNil(keychain.tokens(sourceID, synchronizable: false))
        }
    }

    func testSigningInAgainWithSyncOffStaysOnThisDevice() async throws {
        keychain.putTokens(pair(1), sourceID: sourceID, synchronizable: true)
        SourceCloudSyncOptOutRegistry.update(optedOutSourceIDs: [sourceID])
        try await CredentialKeychain.withTestDriver(keychain.driver()) {
            let saved = await makeManager().saveTokens(pair(5))
            XCTAssertTrue(saved)
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: false)?.refreshToken, "refresh-5")
            let spent = try await refresh(makeManager(), to: 6)
            XCTAssertEqual(spent, "refresh-5")
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: false)?.refreshToken, "refresh-6")
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: true)?.refreshToken, "refresh-1", "别的设备那份不动")

            XCTAssertTrue(CloudTokenManager.deleteStoredCredentials(for: sourceID))
            XCTAssertNil(keychain.tokens(sourceID, synchronizable: false))
            XCTAssertEqual(keychain.tokens(sourceID, synchronizable: true)?.refreshToken, "refresh-1")
        }
    }
}

/// 音乐源密码在内存里记着。回到 App 时重新读一次,别的设备改过的密码才用得上。
@MainActor
final class SourcePasswordRereadTests: XCTestCase {
    private let keychain = InMemoryCredentialKeychainStore()
    private let account = "password-reread-" + UUID().uuidString
    private var item: InMemoryCredentialKeychainStore.Key {
        .init(service: PrimuseConstants.keychainServiceName, account: account, synchronizable: false)
    }

    override func tearDown() async throws {
        KeychainService.invalidateCache(for: account)
        try await super.tearDown()
    }

    func testAPasswordChangedOnAnotherDeviceIsUsedAfterReturningToTheApp() {
        CredentialKeychain.withTestDriver(keychain.driver()) {
            XCTAssertTrue(KeychainService.setPassword("first", for: account))
            keychain.put(Data("second".utf8), for: item)
            XCTAssertEqual(KeychainService.passwordLookup(for: account).password, "first")
            KeychainService.rereadPasswordsOnNextUse()
            XCTAssertEqual(KeychainService.passwordLookup(for: account).password, "second")
        }
    }

    func testAKeychainThatCannotBeReadKeepsTheLastPassword() {
        CredentialKeychain.withTestDriver(keychain.driver()) {
            XCTAssertTrue(KeychainService.setPassword("first", for: account))
            KeychainService.rereadPasswordsOnNextUse()
            keychain.readFailure = errSecInteractionNotAllowed
            XCTAssertEqual(KeychainService.passwordLookup(for: account).password, "first", "空密码去登录,NAS 会记一次失败")
            keychain.readFailure = nil
            keychain.put(Data("second".utf8), for: item)
            XCTAssertEqual(KeychainService.passwordLookup(for: account).password, "second")
        }
    }

    func testAForgottenPasswordDoesNotComeBack() {
        CredentialKeychain.withTestDriver(keychain.driver()) {
            XCTAssertTrue(KeychainService.setPassword("first", for: account))
            KeychainService.rereadPasswordsOnNextUse()
            KeychainService.invalidateCache(for: account)
            keychain.readFailure = errSecInteractionNotAllowed
            XCTAssertNil(KeychainService.passwordLookup(for: account).password)
        }
    }
}
