import Foundation
import Testing
@testable import PrimuseKit

@Suite("Signing in to an existing cloud source again on Apple TV")
struct CloudSignInAgainPolicyTests {
    @Test("Each cloud drive gets the sign-in flow it supports")
    func methods() {
        #expect(CloudSignInAgainPolicy.method(
            for: .googleDrive, usesCompanion: true, usesDeviceCode: true, hasBuiltInClient: true, hasStoredClient: false
        ) == .companion)
        #expect(CloudSignInAgainPolicy.method(
            for: .pan115, usesCompanion: false, usesDeviceCode: true, hasBuiltInClient: true, hasStoredClient: false
        ) == .pan115)
        #expect(CloudSignInAgainPolicy.method(
            for: .pan115, usesCompanion: false, usesDeviceCode: true, hasBuiltInClient: false, hasStoredClient: false
        ) == .pan115)
        #expect(CloudSignInAgainPolicy.method(
            for: .aliyunDrive, usesCompanion: false, usesDeviceCode: true, hasBuiltInClient: false, hasStoredClient: true
        ) == .deviceCode)
        #expect(CloudSignInAgainPolicy.method(
            for: .aliyunDrive, usesCompanion: false, usesDeviceCode: true, hasBuiltInClient: false, hasStoredClient: false
        ) == .clientThenDeviceCode)
        #expect(CloudSignInAgainPolicy.method(
            for: .drime, usesCompanion: false, usesDeviceCode: false, hasBuiltInClient: false, hasStoredClient: false
        ) == .apiToken)
        #expect(CloudSignInAgainPolicy.method(
            for: .pan123, usesCompanion: false, usesDeviceCode: false, hasBuiltInClient: false, hasStoredClient: true
        ) == .clientCredentials)
        #expect(CloudSignInAgainPolicy.method(
            for: .pan123, usesCompanion: false, usesDeviceCode: false, hasBuiltInClient: true, hasStoredClient: false
        ) == nil)
        #expect(CloudSignInAgainPolicy.method(
            for: .smb, usesCompanion: false, usesDeviceCode: false, hasBuiltInClient: false, hasStoredClient: false
        ) == nil)
    }

    @Test("115 refresh tokens are usable on Apple TV without a stored client ID")
    func usability() {
        let pan115RefreshOnly = SourceCredential(refreshToken: "rt-only")
        #expect(TVCloudCredentialUsabilityPolicy.isUsable(
            type: .pan115, credential: pan115RefreshOnly, hasBuiltInClient: false
        ))
        #expect(!TVCloudCredentialUsabilityPolicy.isUsable(
            type: .pan115, credential: SourceCredential(), hasBuiltInClient: false
        ))
        #expect(!TVCloudCredentialUsabilityPolicy.isUsable(
            type: .aliyunDrive, credential: pan115RefreshOnly, hasBuiltInClient: false
        ))
        #expect(TVCloudCredentialUsabilityPolicy.isUsable(
            type: .oneDrive, credential: pan115RefreshOnly, hasBuiltInClient: true
        ))
        #expect(!TVCloudCredentialUsabilityPolicy.isUsable(
            type: .drime, credential: pan115RefreshOnly, hasBuiltInClient: false
        ))
        #expect(TVCloudCredentialUsabilityPolicy.isUsable(
            type: .drime, credential: SourceCredential(token: "api-token"), hasBuiltInClient: false
        ))
        #expect(TVCloudCredentialUsabilityPolicy.isUsable(
            type: .pan123, credential: SourceCredential(clientID: "id", clientSecret: "secret"), hasBuiltInClient: false
        ))
    }

    @Test("115 form policy aligns Refresh Token, App ID QR sign-in, and edit preservation")
    func pan115FormPolicy() {
        #expect(TVPan115AuthFormPolicy.preferredMethod(chosen: nil, isEditingSource: false, hasClientID: false) == .refreshToken)
        #expect(TVPan115AuthFormPolicy.preferredMethod(chosen: nil, isEditingSource: false, hasClientID: true) == .qrCode)
        #expect(TVPan115AuthFormPolicy.preferredMethod(chosen: nil, isEditingSource: true, hasClientID: true) == .refreshToken)

        #expect(!TVPan115AuthFormPolicy.canSubmit(
            method: .refreshToken, isEditingSource: false, refreshToken: "   ", appID: "", hasBuiltInClient: false
        ))
        #expect(TVPan115AuthFormPolicy.canSubmit(
            method: .refreshToken, isEditingSource: false, refreshToken: "rt-115", appID: "", hasBuiltInClient: false
        ))
        #expect(TVPan115AuthFormPolicy.canSubmit(
            method: .refreshToken, isEditingSource: true, refreshToken: "", appID: "", hasBuiltInClient: false
        ))
        #expect(!TVPan115AuthFormPolicy.canSubmit(
            method: .qrCode, isEditingSource: false, refreshToken: "", appID: "", hasBuiltInClient: false
        ))
        #expect(TVPan115AuthFormPolicy.canSubmit(
            method: .qrCode, isEditingSource: false, refreshToken: "", appID: "100001", hasBuiltInClient: false
        ))
        #expect(!TVPan115AuthFormPolicy.requiresClientSecret(for: .pan115))
        #expect(TVPan115AuthFormPolicy.requiresClientSecret(for: .aliyunDrive))
        #expect(TVPan115AuthFormPolicy.requiresClientSecret(for: .pan123))
    }

    @Test("iOS and macOS manual reauthorization covers every OAuth/token cloud drive")
    func manualReauthorizationSupport() {
        let expectedSupported: Set<MusicSourceType> = [
            .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox,
            .drime, .pan115, .pan123, .guangya, .pcloud,
        ]
        for type in MusicSourceType.allCases {
            #expect(
                CloudReauthorizationPolicy.supportsManualReauthorization(for: type) == expectedSupported.contains(type),
                "Unexpected manual reauthorization support for \(type.rawValue)"
            )
        }
    }

    @Test("Account choice and post-authorization action adapt to reauthorization")
    func reauthorizationFlowBehavior() {
        #expect(!CloudReauthorizationPolicy.showsAccountChoice(
            hasAnotherSourceOfSameProvider: false, isReauthorizing: false
        ))
        #expect(CloudReauthorizationPolicy.showsAccountChoice(
            hasAnotherSourceOfSameProvider: true, isReauthorizing: false
        ))
        #expect(CloudReauthorizationPolicy.showsAccountChoice(
            hasAnotherSourceOfSameProvider: false, isReauthorizing: true
        ))

        #expect(CloudReauthorizationPolicy.postAuthorizationAction(
            isReauthorizing: false, usesExternalFilePicker: false
        ) == .browseDirectories)
        #expect(CloudReauthorizationPolicy.postAuthorizationAction(
            isReauthorizing: true, usesExternalFilePicker: false
        ) == .dismiss)
        #expect(CloudReauthorizationPolicy.postAuthorizationAction(
            isReauthorizing: false, usesExternalFilePicker: true
        ) == .dismiss)
        #expect(CloudReauthorizationPolicy.postAuthorizationAction(
            isReauthorizing: true, usesExternalFilePicker: true
        ) == .dismiss)
    }

    @Test("Auth alert recovery routes cloud drives to cloud reauthorization")
    func authAlertRecoveryRouting() {
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .synology) == .synologyRecovery)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .synologyAudioStation) == .synologyRecovery)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .pan115) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .baiduPan) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .aliyunDrive) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .googleDrive) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .oneDrive) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .dropbox) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .pan123) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .guangya) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .pcloud) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .drime) == .cloudReauthorization)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .infiniCloud) == .editSource)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .webdav) == .editSource)
        #expect(CloudReauthorizationPolicy.authAlertRecoveryTarget(for: .subsonic) == .editSource)
    }

    @Test("Editing custom OAuth app credentials preserves existing secret on blank password")
    func customOAuthCredentialsEditPolicy() {
        #expect(!CloudAppCredentialsEditPolicy.needsExistingLookup(
            isEditing: false, enteredClientID: "app-1", enteredClientSecret: ""
        ))
        #expect(!CloudAppCredentialsEditPolicy.needsExistingLookup(
            isEditing: true, enteredClientID: "app-1", enteredClientSecret: "new-secret"
        ))
        #expect(!CloudAppCredentialsEditPolicy.needsExistingLookup(
            isEditing: true, enteredClientID: "   ", enteredClientSecret: ""
        ))
        #expect(CloudAppCredentialsEditPolicy.needsExistingLookup(
            isEditing: true, enteredClientID: "app-1", enteredClientSecret: "  "
        ))

        // Unrelated edit with same client ID preserves stored secret without mutating Keychain.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: true,
            enteredClientID: " app-1 ",
            enteredClientSecret: "",
            existing: .found(clientID: "app-1", clientSecret: "stored-secret")
        ) == .keepExisting)

        // Switching to a different client ID with blank secret does not carry over the old secret.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: true,
            enteredClientID: "app-2",
            enteredClientSecret: "",
            existing: .found(clientID: "app-1", clientSecret: "stored-secret")
        ) == .save(clientID: "app-2", clientSecret: nil))

        // Entering a new secret updates both client ID and secret.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: true,
            enteredClientID: "app-1",
            enteredClientSecret: " rotated ",
            existing: .found(clientID: "app-1", clientSecret: "stored-secret")
        ) == .save(clientID: "app-1", clientSecret: "rotated"))

        // Existing Keychain record missing still saves the entered client ID.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: true,
            enteredClientID: "app-1",
            enteredClientSecret: "",
            existing: .notFound
        ) == .save(clientID: "app-1", clientSecret: nil))

        // Temporary Keychain read failure aborts instead of wiping an unreadable secret.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: true,
            enteredClientID: "app-1",
            enteredClientSecret: "",
            existing: .unavailable
        ) == .abortUnavailable)

        // Clearing client ID deletes stored app credentials.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: true,
            enteredClientID: "  ",
            enteredClientSecret: "ignored",
            existing: .found(clientID: "app-1", clientSecret: "stored-secret")
        ) == .delete)

        // Creating a new source saves entered values directly.
        #expect(CloudAppCredentialsEditPolicy.resolve(
            isEditing: false,
            enteredClientID: "app-new",
            enteredClientSecret: "",
            existing: .notFound
        ) == .save(clientID: "app-new", clientSecret: nil))

        // Unsaved custom credential changes disable in-sheet reauthorization until saved.
        #expect(!CloudAppCredentialsEditPolicy.hasUnsavedChanges(
            savedClientID: "app-1", enteredClientID: " app-1 ", enteredClientSecret: "  "
        ))
        #expect(CloudAppCredentialsEditPolicy.hasUnsavedChanges(
            savedClientID: "app-1", enteredClientID: "app-2", enteredClientSecret: ""
        ))
        #expect(CloudAppCredentialsEditPolicy.hasUnsavedChanges(
            savedClientID: "app-1", enteredClientID: "app-1", enteredClientSecret: "new-secret"
        ))
    }
}
