import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 新建网盘源时草稿的两头：丢掉时不留钥匙串和目录名，落库时补上授权拿到的账号和所选目录的名字。
@MainActor
final class CloudDriveCreationStageTests: XCTestCase {
    func testDiscardingADraftRemovesItsTokensAppCredentialsAndFolderNames() async {
        let sourceID = "draft-\(UUID().uuidString)"
        let manager = CloudTokenManager(sourceID: sourceID)
        let savedTokens = await manager.saveTokens(.init(accessToken: "access", refreshToken: "refresh"))
        let savedCredentials = await manager.saveAppCredentials(.init(clientId: "client", clientSecret: "secret"))
        XCTAssertTrue(savedTokens)
        XCTAssertTrue(savedCredentials)
        CloudDirectoryNameStore.saveName("Music", for: "folder-1", sourceID: sourceID)

        CloudDriveCreationStage.discardStoredCredentials(sourceID: sourceID)

        let reread = CloudTokenManager(sourceID: sourceID)
        if case .found = await reread.lookupTokens() {
            XCTFail("A discarded draft must not leave its tokens in the Keychain")
        }
        if case .found = await reread.lookupAppCredentials() {
            XCTFail("A discarded draft must not leave its app credentials in the Keychain")
        }
        XCTAssertTrue(CloudDirectoryNameStore.displayNames(for: sourceID).isEmpty)
    }

    func testCommitWritesTheStagedAccountAndOnlyTheSelectedFolderNames() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudDriveCreationStageTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SourcesStore(storageDirectoryURL: directory)

        var draft = CloudDriveSourceFlowPolicy.draftSource(type: .oneDrive, name: "OneDrive")
        draft.extraConfig = MusicSource.encodeScannedDirectories(["folder-1"], into: nil, type: .oneDrive)
        CloudDirectoryNameStore.saveName("  Music ", for: "folder-1", sourceID: draft.id)
        CloudDirectoryNameStore.saveName("Elsewhere", for: "folder-2", sourceID: draft.id)
        defer { CloudDirectoryNameStore.deleteAll(for: draft.id) }
        let uid = "uid-\(UUID().uuidString)"
        let account = CloudAccount(
            id: CloudAccount.deriveID(provider: .oneDrive, accountUID: uid),
            provider: .oneDrive,
            accountUID: uid,
            createdAt: Date()
        )

        let prepared = CloudDriveCreationStage.preparedForCommit(draft, account: account, sourcesStore: store)

        XCTAssertEqual(prepared.cloudAccountID, account.id)
        XCTAssertEqual(prepared.scannedDirectoryDisplayNames, ["folder-1": "Music"])
        XCTAssertNotNil(store.account(id: account.id))
        XCTAssertEqual(prepared.scannedDirectories, ["folder-1"])
        XCTAssertNil(store.source(id: draft.id), "Preparing a draft must not save it; the add sheet does that")

        let withoutAccount = CloudDriveCreationStage.preparedForCommit(draft, account: nil, sourcesStore: store)
        XCTAssertNil(withoutAccount.cloudAccountID)
    }

    /// 登录会话起不来时,系统可能先调完成回调、`start()` 又返回 false:后到的那份结果丢掉,不再恢复第二次(重复恢复会闪退)。
    func testASecondAnswerFromTheSignInSessionIsIgnored() async throws {
        let callback = try XCTUnwrap(URL(string: "primuse://callback?code=first"))
        let answered: URL = try await withCheckedThrowingContinuation { continuation in
            let reply = WebAuthenticationReply(continuation)
            reply.finish(.success(callback))
            reply.finish(.failure(OAuthError.userCancelled))
        }
        XCTAssertEqual(answered, callback)
    }
}
