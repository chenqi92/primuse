import Foundation
import Testing
@testable import PrimuseKit

/// `https://demo.jellyfin.org/stable/System/Info/Public` 的正文(见 `SourceServiceFingerprintTests`)。
private let jellyfinPublicInfo = """
{"LocalAddress":"http://172.17.0.2:8096/stable","ServerName":"Stable Demo","Version":"12.1.0",\
"ProductName":"Jellyfin Server","OperatingSystem":"","Id":"f0b3381645f04afb9a0e392e74b6a1b0",\
"StartupWizardCompleted":true}
"""

private let plexIdentityXML = """
<?xml version="1.0" encoding="UTF-8"?>
<MediaContainer size="0" claimed="1" machineIdentifier="0123456789ABCDEF0123456789abcdef01234567" version="1.41.3.9314">
</MediaContainer>
"""

private let plexIdentityJSON = """
{"MediaContainer":{"size":0,"claimed":true,"machineIdentifier":"0123456789abcdef0123456789abcdef01234567","version":"1.41.3"}}
"""

@Suite("Server identity probe")
struct ServerIdentityProbeTests {
    private func read(_ body: String, status: Int = 200, type: MusicSourceType) -> ServerIdentityProbe.Reading {
        ServerIdentityProbe.read(statusCode: status, body: Data(body.utf8), sourceType: type)
    }

    @Test("Only protocols with a stable pre-auth identity are covered")
    func coverage() {
        #expect(ServerIdentityProbe.isCovered(.jellyfin))
        #expect(ServerIdentityProbe.isCovered(.emby))
        #expect(ServerIdentityProbe.isCovered(.plex))
        for type in [MusicSourceType.smb, .webdav, .ftp, .nfs, .sftp, .navidrome, .subsonic, .synology,
                     .synologyAudioStation, .fnMusic, .audiobookshelf, .daoliyu, .upnp, .qnap, .ugreen] {
            #expect(!ServerIdentityProbe.isCovered(type))
            #expect(ServerIdentityProbe.path(for: type) == nil)
        }
        #expect(ServerIdentityProbe.family(for: .jellyfin) == ServerIdentityProbe.family(for: .emby))
    }

    @Test("Jellyfin and Emby report their Id")
    func mediaBrowser() {
        #expect(read(jellyfinPublicInfo, type: .jellyfin) == .observation(.identity("f0b3381645f04afb9a0e392e74b6a1b0")))
        #expect(read(#"{"ServerName":"Emby","Id":"A1B2C3D4-E5F6-0000-1111-222233334444"}"#, type: .emby)
            == .observation(.identity("a1b2c3d4e5f600001111222233334444")))
    }

    @Test("Plex reports machineIdentifier as XML or JSON")
    func plex() {
        let expected = ServerIdentityProbe.Reading.observation(.identity("0123456789abcdef0123456789abcdef01234567"))
        #expect(read(plexIdentityXML, type: .plex) == expected)
        #expect(read(plexIdentityJSON, type: .plex) == expected)
    }

    @Test("A responder without the identity is not that server")
    func absent() {
        #expect(read("<html>router login</html>", type: .jellyfin) == .observation(.absent))
        #expect(read(#"{"ServerName":"x"}"#, type: .jellyfin) == .observation(.absent))
        #expect(read(#"{"Id":"short"}"#, type: .jellyfin) == .observation(.absent))
        #expect(read(#"{"Id":"has spaces in it"}"#, type: .emby) == .observation(.absent))
        #expect(read("Not Found", status: 404, type: .jellyfin) == .observation(.absent))
        #expect(read(plexIdentityXML, status: 401, type: .plex) == .observation(.absent))
        #expect(read("<MediaContainer/>", type: .plex) == .observation(.absent))
    }

    @Test("Temporary server failures give no verdict")
    func unavailable() {
        for status in [500, 502, 503, 408, 429] {
            #expect(read("Server is loading", status: status, type: .jellyfin) == .unavailable)
        }
    }

    @Test("The request goes under the service root, keeping a reverse-proxy prefix")
    func requestURL() throws {
        let base = try #require(URL(string: "http://192.168.1.10:8096/jellyfin/"))
        #expect(ServerIdentityProbe.requestURL(baseURL: base, sourceType: .jellyfin)?.absoluteString
            == "http://192.168.1.10:8096/jellyfin/System/Info/Public")
        let plex = try #require(URL(string: "http://192.168.1.10:32400"))
        #expect(ServerIdentityProbe.requestURL(baseURL: plex, sourceType: .plex)?.absoluteString
            == "http://192.168.1.10:32400/identity")
        #expect(ServerIdentityProbe.requestURL(baseURL: plex, sourceType: .smb) == nil)
    }

    @Test("Identities compare without case or GUID dashes")
    func normalization() {
        #expect(ServerIdentityProbe.normalized(" F0B33816-45F0-4AFB-9A0E-392E74B6A1B0 ") == "f0b3381645f04afb9a0e392e74b6a1b0")
        #expect(ServerIdentityProbe.normalized("1234567") == nil)
        #expect(ServerIdentityProbe.normalized(String(repeating: "a", count: 129)) == nil)
        #expect(ServerIdentityProbe.normalized("abc/def12345") == nil)
    }
}
