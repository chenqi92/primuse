import Foundation
import PalveniConnect
import PrimuseKit

/// Uses the same active control server and session as playback. No second sign-in or shared password.
struct PalveniFamilySession: Sendable {
    let client: ConnectClient
    let keychain: DeviceKeychain

    var api: PalveniFamilyAPI {
        get throws {
            guard let token = client.sessionToken(), try keychain.sessionToken() == token else {
                throw PalveniFamilyAPI.Failure.expired
            }
            return try PalveniFamilyAPI(controlURL: client.currentControlUrl(), token: token, deviceID: keychain.deviceId())
        }
    }

    /// Called for a restored session too, so a guest can reconnect without reopening Settings.
    /// Returns true only when certificates were actually fetched and applied, so callers can retry
    /// after an offline launch once connectivity returns.
    @discardableResult
    func refreshCertificates() async -> Bool {
        (try? await snapshot()) != nil
    }

    func snapshot() async throws -> PalveniFamilyAPI.Snapshot {
        let response = try await api.snapshot()
        try Task.checkCancellation()
        guard let token = client.sessionToken(), try keychain.sessionToken() == token else {
            throw PalveniFamilyAPI.Failure.expired
        }
        client.setCertificates(certificates: response.certificates)
        return response
    }
}

#if os(iOS) || os(macOS)
import CryptoKit
import LocalAuthentication
import Security

extension PalveniFamilySession {
    private typealias SigningKey = Curve25519.Signing.PrivateKey

    private static func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // Only this installation may approve a request. The second key requires fresh user presence.
    private func presenceItem() throws -> [String: Any] {
        guard let device = try keychain.deviceId(), !device.isEmpty else { throw PalveniFamilyAPI.Failure.expired }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychain.service + ".access-approval",
            kSecAttrAccount as String: device,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    func presencePublicKey() throws -> String {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { throw PresenceError() }
        var query = try presenceItem()
        query[kSecReturnAttributes as String] = true
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let info = result as? [String: Any],
           let key = info[kSecAttrGeneric as String] as? Data, key.count == 32 {
            return Self.hex(key)
        }
        guard status == errSecItemNotFound,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                          .userPresence, nil) else { throw PresenceError() }
        let key = SigningKey()
        var item = try presenceItem()
        item[kSecAttrAccessControl as String] = access
        item[kSecAttrGeneric as String] = key.publicKey.rawRepresentation
        item[kSecValueData as String] = key.rawRepresentation
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw PresenceError() }
        return Self.hex(key.publicKey.rawRepresentation)
    }

    struct PresenceError: Error {}

    func confirmAccess(_ request: PalveniFamilyAPI.Access.Request) async throws {
        let boundAPI = try api
        let message = try request.approvalMessage()
        let deviceID = try keychain.deviceId()
        let token = client.sessionToken()
        let context = LAContext()
        defer { context.invalidate() }
        let reason = request.personal ? String(localized: "palveni.access.personalAuth") : String(localized: "palveni.access.guestAuth")
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                throw PresenceError()
            }
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            throw CancellationError()
        } catch {
            throw PresenceError()
        }
        try Task.checkCancellation()
        var query = try presenceItem()
        query[kSecReturnData as String] = true
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { throw PresenceError() }
        let presence = try SigningKey(rawRepresentation: data)
        let device = try SigningKey(rawRepresentation: keychain.deviceSecret())
        guard Self.hex(presence.publicKey.rawRepresentation) == request.presenceKey,
              Self.hex(device.publicKey.rawRepresentation) == client.devicePublicKey(),
              try keychain.deviceId() == deviceID, try keychain.sessionToken() == token,
              token == client.sessionToken(), Double(request.expiresAt) > Date().timeIntervalSince1970 else {
            throw PalveniFamilyAPI.Failure.expired
        }
        try await boundAPI.approveAccess(request.id, signature: Self.hex(device.signature(for: message)),
                                         presenceSignature: Self.hex(presence.signature(for: message)))
    }
}
#endif
