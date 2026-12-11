import Foundation
import Testing
@testable import PrimuseKit

@Suite("Google Drive with personal OAuth credentials")
struct GoogleDrivePersonalClientPolicyTests {
    private typealias Policy = GoogleDrivePersonalClientPolicy
    private let clientID = "123456789012-abc123def456ghi789.apps.googleusercontent.com"

    @Test("A pasted client ID is trimmed, and the reversed iOS URL scheme is accepted too")
    func normalizesPastedClientIDs() {
        #expect(Policy.normalizedClientID("  \(clientID)\n") == clientID)
        #expect(Policy.normalizedClientID("com.googleusercontent.apps.123456789012-abc123def456ghi789") == clientID)
    }

    @Test("Anything that is not a Google OAuth client ID is rejected", arguments: [
        "",
        "abc",
        "123456789012.apps.googleusercontent.com",
        "-abc.apps.googleusercontent.com",
        "12a-abc.apps.googleusercontent.com",
        "123-ab_c.apps.googleusercontent.com",
        "123-abc.apps.googleusercontent.com.example.com",
        "123-abc",
    ])
    func rejectsOtherText(raw: String) {
        #expect(Policy.normalizedClientID(raw) == nil)
        #expect(Policy.redirectURI(for: raw) == nil)
    }

    @Test("The redirect is the reversed client ID with Google's iOS path")
    func redirectUsesReversedClientID() {
        #expect(Policy.reversedClientID(for: clientID) == "com.googleusercontent.apps.123456789012-abc123def456ghi789")
        #expect(Policy.redirectURI(for: clientID) == "com.googleusercontent.apps.123456789012-abc123def456ghi789:/oauth2redirect")
    }

    @Test("Only a valid ID other than the built-in one counts as personal")
    func personalClientDetection() {
        #expect(Policy.isPersonalClient(clientID, builtInClientID: "999-builtin.apps.googleusercontent.com"))
        #expect(!Policy.isPersonalClient(clientID, builtInClientID: clientID))
        #expect(!Policy.isPersonalClient("not-an-id", builtInClientID: nil))
        #expect(!Policy.isPersonalClient(nil, builtInClientID: nil))
    }

    @Test("Only a token that can read the whole drive is accepted, with or without write access")
    func requiresDriveReadAccess() {
        let key = GoogleDrivePickerPolicy.oauthScopeExtraKey
        #expect(Policy.grantsFolderAccess(tokenExtra: [key: Policy.readOnlyScope]))
        #expect(Policy.grantsFolderAccess(tokenExtra: [key: Policy.readWriteScope]))
        #expect(!Policy.grantsFolderAccess(tokenExtra: [key: GoogleDrivePickerPolicy.fileScope]))
        #expect(!Policy.grantsFolderAccess(tokenExtra: nil))
    }

    @Test("The write-back switch picks between full and read-only Drive access")
    func writeBackSwitchPicksScope() {
        let key = GoogleDrivePickerPolicy.oauthScopeExtraKey
        #expect(Policy.scopes(allowsWriting: true) == [GoogleDrivePickerPolicy.legacyFullDriveScope])
        #expect(Policy.scopes(allowsWriting: false) == [GoogleDrivePickerPolicy.legacyReadOnlyDriveScope])
        #expect(Policy.grantsWriting(tokenExtra: [key: "openid \(Policy.readWriteScope)"]))
        #expect(!Policy.grantsWriting(tokenExtra: [key: Policy.readOnlyScope]))
        #expect(!Policy.grantsWriting(tokenExtra: nil))
    }

    @Test("A Mac signs in with a desktop client and its secret; an iPhone with an iOS client")
    func clientKindFollowsTheDevice() {
        #expect(Policy.loopbackRedirectURI(port: 53682) == "http://127.0.0.1:53682")
        #expect(Policy.normalizedClientSecret("  GOCSPX-abc_DEF-123\n") == "GOCSPX-abc_DEF-123")
        #expect(Policy.normalizedClientSecret("   ") == nil)
        #expect(Policy.normalizedClientSecret("GOCSPX abc") == nil)
        #expect(Policy.canSignIn(withClientSecret: "GOCSPX-abc", onMac: true))
        #expect(!Policy.canSignIn(withClientSecret: nil, onMac: true))
        #expect(Policy.canSignIn(withClientSecret: nil, onMac: false))
        #expect(Policy.canSignIn(withClientSecret: " ", onMac: false))
        #expect(!Policy.canSignIn(withClientSecret: "GOCSPX-abc", onMac: false))
    }

    @Test("Signing in on the phone for an Apple TV keeps folder browsing for personal credentials")
    func tvSignInThroughThePhone() {
        let builtIn = "999-builtin.apps.googleusercontent.com"
        let personal = GoogleDrivePickerPolicy.proxyLoginAuthorization(
            existingExtra: nil, payloadScope: Policy.readWriteScope, payloadPickedFileIDs: nil,
            clientID: clientID, builtInClientID: builtIn
        )
        #expect(personal.accessMode == .personalClient)
        let standard = GoogleDrivePickerPolicy.proxyLoginAuthorization(
            existingExtra: nil, payloadScope: GoogleDrivePickerPolicy.fileScope, payloadPickedFileIDs: ["a"],
            clientID: builtIn, builtInClientID: builtIn
        )
        #expect(standard.accessMode == .pickedFiles)
        let legacyWholeDrive = GoogleDrivePickerPolicy.proxyLoginAuthorization(
            existingExtra: nil, payloadScope: Policy.readWriteScope, payloadPickedFileIDs: nil,
            clientID: builtIn, builtInClientID: builtIn
        )
        #expect(legacyWholeDrive.accessMode == .legacyFullDrive)
    }

    @Test("The Apple TV code carries the personal client ID so the phone does not ask for it again")
    func tvCodeCarriesPersonalClientID() throws {
        let endpoint = LANPairLink(host: "192.168.1.50", port: 54321, key: Data(repeating: 7, count: 32),
                                   pairCode: "123456", protocolVersion: LANPairLink.currentProtocolVersion)
        let link = LANCloudAuthorizationLink(endpoint: endpoint, provider: .googleDrive, personalClientID: clientID)
        let parsed = try #require(LANCloudAuthorizationLink(url: URL(string: link.qrContent)!))
        #expect(parsed.personalClientID == clientID)
        #expect(parsed.endpoint.pairCode == "123456")
        let plain = try #require(LANCloudAuthorizationLink(
            url: URL(string: LANCloudAuthorizationLink(endpoint: endpoint, provider: .googleDrive).qrContent)!
        ))
        #expect(plain.personalClientID == nil)
        #expect(LANCloudAuthorizationLink(endpoint: endpoint, provider: .googleDrive, personalClientID: "junk")
            .personalClientID == nil)
    }

    @Test("A personal-credential source browses folders, and asks again if its token can only see picked files")
    func personalClientListsFolders() {
        let key = GoogleDrivePickerPolicy.oauthScopeExtraKey
        #expect(GoogleDrivePickerPolicy.listingDecision(
            storedMode: .personalClient, tokenExtra: .found([key: Policy.readWriteScope]), path: "1AbCfolder"
        ) == .legacyFolders)
        #expect(GoogleDrivePickerPolicy.listingDecision(
            storedMode: .personalClient, tokenExtra: .found([key: GoogleDrivePickerPolicy.fileScope]), path: "/"
        ) == .requiresReselection)
    }

    @Test("Only Google Drive sources on the standard connection use the file picker")
    func pickerFollowsTheSource() {
        var source = MusicSource(name: "GD", type: .googleDrive)
        #expect(source.usesExternalFilePicker)
        source.googleDriveAccessMode = .pickedFiles
        #expect(source.usesExternalFilePicker)
        source.googleDriveAccessMode = .personalClient
        #expect(!source.usesExternalFilePicker)
        #expect(source.usesGoogleDrivePersonalClient)
        #expect(!source.usesGoogleDrivePickedFiles)
        #expect(!MusicSource(name: "OD", type: .oneDrive).usesExternalFilePicker)
    }

    @Test("The legacy whole-drive reminder is not shown for personal credentials")
    func noLegacyReminder() {
        #expect(!GoogleDrivePickerPolicy.showsLegacyAccessReminder(storedMode: .personalClient, configuredRoots: ["1Ab"]))
    }

    @Test("Authorizing with personal credentials does not open the file picker")
    func noPickerParameters() {
        let parameters = CloudOAuthAccountSelectionPolicy.authorizationParameters(
            provider: .googleDrive, intent: .standard, usesGoogleFilePicker: false
        )
        #expect(parameters["trigger_onepick"] == nil)
        #expect(parameters["allow_multiple"] == nil)
        #expect(parameters["access_type"] == "offline")
        #expect(parameters["prompt"] == "consent")
        let picker = CloudOAuthAccountSelectionPolicy.authorizationParameters(provider: .googleDrive, intent: .standard)
        #expect(picker["trigger_onepick"] == "true")
    }
}
