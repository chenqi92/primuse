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
    func refreshCertificates() async {
        _ = try? await snapshot()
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
