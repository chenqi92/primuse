import Foundation
import Testing
@testable import PrimuseKit

@Suite("AICredentialStoragePolicy LAN transfer isolation")
struct AICredentialTransferMigrationTests {
    @Test func transferredAIAPIKeyNeverMigratesToICloudKeychain() throws {
        let profileID = UUID()
        let configuration = AIRemoteProviderConfiguration(
            id: profileID,
            baseURL: "https://api.example.com/v1"
        )
        let accounts = [
            AICredentialStoragePolicy.legacyAccount(profileID: profileID),
            try AICredentialStoragePolicy.account(
                profileID: profileID,
                baseURL: configuration.baseURL,
                allowInsecureLocalHTTP: false
            ),
            try AICredentialStoragePolicy.scopedAccount(configuration: configuration),
        ]
        for account in accounts {
            #expect(!AICredentialStoragePolicy.isEligibleForICloudMigration(
                account: account,
                storedDeviceOnly: true,
                isTransferredSecret: true
            ))
            #expect(!AICredentialStoragePolicy.isEligibleForICloudMigration(
                account: account,
                storedDeviceOnly: false,
                isTransferredSecret: true
            ))
            // Legacy non-transferred AI API keys remain eligible for migration.
            #expect(AICredentialStoragePolicy.isEligibleForICloudMigration(
                account: account,
                storedDeviceOnly: true,
                isTransferredSecret: false
            ))
        }
    }
}
