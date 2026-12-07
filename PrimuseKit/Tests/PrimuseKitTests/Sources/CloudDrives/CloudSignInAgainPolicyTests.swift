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
}
