#if os(tvOS)
import Foundation
import PrimuseKit
import Security
import XCTest
@testable import PrimuseTV

/// 电视上播放(`TVCredentialStore`)和扫描(`CloudTokenManager`)用同一份网盘登录。钥匙串里有本机项和 iCloud 项两条时,
/// 两边必须读同一条、写回同一条:各用各的,先刷新的那边会让另一边的刷新令牌作废。
@MainActor
final class TVCloudCredentialStorageTests: XCTestCase {
    private let keychain = InMemoryCredentialKeychainStore()
    private let source = MusicSource(id: "tv-storage-" + UUID().uuidString, name: "Drive", type: .baiduPan, authType: .oauth)
    private let syncSettings = [CloudSyncChannel.masterDefaultsKey, CloudSyncChannel.credentials.defaultsKey]
    private var previousSettings: [Any?] = []

    override func setUp() async throws {
        try await super.setUp()
        previousSettings = syncSettings.map { UserDefaults.standard.object(forKey: $0) }
        for key in syncSettings { UserDefaults.standard.set(true, forKey: key) }
    }

    override func tearDown() async throws {
        for (key, value) in zip(syncSettings, previousSettings) {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        try await super.tearDown()
    }

    private func pair(_ number: Int) -> CloudTokenManager.Tokens {
        .init(accessToken: "access-\(number)", refreshToken: "refresh-\(number)")
    }

    private func entry(_ number: Int, clientID: String? = nil, clientSecret: String? = nil) -> CredentialEntry {
        CredentialEntry(
            token: "access-\(number)", refreshToken: "refresh-\(number)", clientID: clientID, clientSecret: clientSecret
        )
    }

    /// 播放换来的新令牌,和播放解析器一样存。
    private func savePlaybackRefresh(_ number: Int) -> Bool {
        TVCredentialStore.saveOAuthRefresh(
            sourceID: source.id,
            refresh: CloudCredentialRefresh(
                credential: SourceCredential(token: "access-\(number)", refreshToken: "refresh-\(number)"),
                expiresAt: nil, tokenType: nil
            ),
            synchronizable: TVCredentialStore.hasSynchronizableOAuthCredential(sourceID: source.id)
        )
    }

    private func scanningRefreshToken() async -> String? {
        await CloudTokenManager(sourceID: source.id).getTokens()?.refreshToken
    }

    private var playbackRefreshToken: String? {
        TVCredentialStore.credential(for: source, bundle: nil).refreshToken
    }

    private func appClientKey(synchronizable: Bool) -> InMemoryCredentialKeychainStore.Key {
        .init(
            service: CloudTokenManager.serviceName,
            account: CloudCredentialStorageKeyPolicy.appCredentialsKey(sourceID: source.id),
            synchronizable: synchronizable
        )
    }

    func testPlaybackAndScanningReadTheNewerLogin() async {
        keychain.putTokens(pair(1), sourceID: source.id, synchronizable: false)
        keychain.putTokens(pair(2), sourceID: source.id, synchronizable: true)
        await CredentialKeychain.withTestDriver(keychain.driver()) {
            var scanning = await scanningRefreshToken()
            XCTAssertEqual(scanning, "refresh-2", "早先留在电视上的那份是旧的")
            XCTAssertEqual(playbackRefreshToken, "refresh-2")

            // iCloud 那条没写成的时候,新的一对只在电视上。
            keychain.putTokens(pair(3), sourceID: source.id, synchronizable: false)
            scanning = await scanningRefreshToken()
            XCTAssertEqual(scanning, "refresh-3")
            XCTAssertEqual(playbackRefreshToken, "refresh-3")
        }
    }

    func testALoginFromAnotherAppleIDStaysOnTheTVAndInUse() async {
        keychain.putTokens(pair(1), sourceID: source.id, synchronizable: true)
        await CredentialKeychain.withTestDriver(keychain.driver()) {
            XCTAssertTrue(TVCredentialStore.syncIncomingOAuthCredential(
                sourceID: source.id, sourceType: .baiduPan, entry: entry(7, clientID: "other-client"),
                synchronizable: false, transferred: true
            ))
            // 之后 iCloud 那条又被它自己的设备更新过,也轮不到它。
            keychain.putTokens(pair(2), sourceID: source.id, synchronizable: true)
            let scanning = await scanningRefreshToken()
            XCTAssertEqual(scanning, "refresh-7")
            XCTAssertEqual(playbackRefreshToken, "refresh-7")
            XCTAssertEqual(TVCredentialStore.credential(for: source, bundle: nil).clientID, "other-client")

            XCTAssertTrue(savePlaybackRefresh(8))
            XCTAssertEqual(keychain.tokens(source.id, synchronizable: false)?.refreshToken, "refresh-8")
            XCTAssertEqual(keychain.tokens(source.id, synchronizable: true)?.refreshToken, "refresh-2")
            XCTAssertTrue(CloudTokenManager.isTransferredLocalItem(
                key: CloudCredentialStorageKeyPolicy.tokenKey(sourceID: source.id)
            ))
        }
    }

    /// 手机和电视用同一个 Apple ID 时,扫码传过来的就是 iCloud 钥匙串里那份:不另存,继续共用。
    func testTheSameLoginSentOverTheLocalNetworkStaysShared() async throws {
        keychain.putTokens(pair(0), sourceID: source.id, synchronizable: false)
        keychain.putTokens(pair(1), sourceID: source.id, synchronizable: true)
        let client = Data(#"{"clientId":"client","clientSecret":"secret"}"#.utf8)
        keychain.put(client, for: appClientKey(synchronizable: true))
        await CredentialKeychain.withTestDriver(keychain.driver()) {
            XCTAssertTrue(TVCredentialStore.syncIncomingOAuthCredential(
                sourceID: source.id, sourceType: .baiduPan,
                entry: entry(1, clientID: "client", clientSecret: "secret"),
                synchronizable: false, transferred: true
            ))
            XCTAssertNil(keychain.tokens(source.id, synchronizable: false), "旧的本机项也不留")
            XCTAssertNil(keychain.items[appClientKey(synchronizable: false)])

            XCTAssertTrue(savePlaybackRefresh(2))
            XCTAssertEqual(keychain.tokens(source.id, synchronizable: true)?.refreshToken, "refresh-2", "手机接着用的就是这一对")
            XCTAssertNil(keychain.tokens(source.id, synchronizable: false))
            let scanning = await scanningRefreshToken()
            XCTAssertEqual(scanning, "refresh-2")
        }
    }

    /// 局域网带来的登录后来换成 iCloud 凭据包里的:旧标记不能留在那一条上,否则它一直被当成只归这台电视。
    func testReplacingATransferredLoginClearsItsMark() async {
        keychain.putTokens(
            pair(7), sourceID: source.id, synchronizable: false, marker: KeychainService.transferredSecretMarker
        )
        let key = CloudCredentialStorageKeyPolicy.tokenKey(sourceID: source.id)
        await CredentialKeychain.withTestDriver(keychain.driver()) {
            XCTAssertTrue(CloudTokenManager.isTransferredLocalItem(key: key))
            XCTAssertTrue(TVCredentialStore.syncIncomingOAuthCredential(
                sourceID: source.id, sourceType: .baiduPan, entry: entry(3), synchronizable: false
            ))
            XCTAssertFalse(CloudTokenManager.isTransferredLocalItem(key: key))
            let scanning = await scanningRefreshToken()
            XCTAssertEqual(scanning, "refresh-3")
            XCTAssertEqual(playbackRefreshToken, "refresh-3")
        }
    }
}
#endif
