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
        ) == .deviceCode)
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
}
