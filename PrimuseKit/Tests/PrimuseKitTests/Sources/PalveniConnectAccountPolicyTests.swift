import Foundation
import Testing
@testable import PrimuseKit

struct PalveniConnectAccountPolicyTests {
    // MARK: - 控制端地址

    @Test func aBareHostIsReachedOverHTTPS() {
        #expect(PalveniConnectServerAddress.normalized("connect.example.com") == .success("https://connect.example.com"))
        #expect(PalveniConnectServerAddress.normalized("  Connect.Example.com:3341/ ")
            == .success("https://connect.example.com:3341"))
        #expect(PalveniConnectServerAddress.normalized("HTTPS://Connect.Example.com/api//")
            == .success("https://connect.example.com/api"))
    }

    @Test func cleartextIsOnlyAllowedOnLoopback() {
        #expect(PalveniConnectServerAddress.normalized("http://connect.example.com") == .failure(.insecure))
        #expect(PalveniConnectServerAddress.normalized("http://192.168.1.10:3340") == .failure(.insecure))
        #expect(PalveniConnectServerAddress.normalized("http://127.0.0.1:3340") == .success("http://127.0.0.1:3340"))
        #expect(PalveniConnectServerAddress.normalized("http://localhost:3340/") == .success("http://localhost:3340"))
    }

    @Test func addressesTheClientCannotUseAreRejected() {
        #expect(PalveniConnectServerAddress.normalized("   ") == .failure(.empty))
        #expect(PalveniConnectServerAddress.normalized("ftp://connect.example.com") == .failure(.invalid))
        #expect(PalveniConnectServerAddress.normalized("https://user:pw@connect.example.com") == .failure(.invalid))
        #expect(PalveniConnectServerAddress.normalized("https://connect.example.com/?a=1") == .failure(.invalid))
        #expect(PalveniConnectServerAddress.normalized("https://") == .failure(.invalid))
        #expect(PalveniConnectServerAddress.normalizedOrNil(nil) == nil)
        #expect(PalveniConnectServerAddress.normalizedOrNil("") == nil)
    }

    @Test func theSameServerIsRecognisedHoweverItWasTyped() {
        #expect(PalveniConnectServerAddress.isSameServer("connect.example.com", "https://Connect.example.com/"))
        #expect(!PalveniConnectServerAddress.isSameServer("connect.example.com", "connect.example.com:3341"))
        #expect(!PalveniConnectServerAddress.isSameServer("", ""))
        #expect(!PalveniConnectServerAddress.isSameServer("http://connect.example.com", "http://connect.example.com"))
    }

    @Test func alternateEntriesAreNormalisedAndDeduplicated() {
        #expect(PalveniConnectServerAddress.alternates(
            "entry-b.example.com, https://Entry-C.example.com/  entry-b.example.com",
            primary: "https://connect.example.com"
        ) == ["https://entry-b.example.com", "https://entry-c.example.com"])
        // 和主地址相同的、不能用的都不算备用入口。
        #expect(PalveniConnectServerAddress.alternates(
            "Connect.example.com http://entry-b.example.com ftp://entry-c.example.com",
            primary: "connect.example.com"
        ).isEmpty)
        #expect(PalveniConnectServerAddress.alternates(nil, primary: "connect.example.com").isEmpty)
        #expect(PalveniConnectServerAddress.alternates("  ", primary: "connect.example.com").isEmpty)
    }

    // MARK: - 服务配给源

    @Test func servicesAreOfferedByKind() {
        #expect(PalveniConnectServiceKindPolicy.matches(kind: "SMB", for: .smb))
        #expect(!PalveniConnectServiceKindPolicy.matches(kind: "http", for: .smb))
        #expect(PalveniConnectServiceKindPolicy.matches(kind: "subsonic", for: .navidrome))
        #expect(PalveniConnectServiceKindPolicy.matches(kind: " https ", for: .jellyfin))
        #expect(!PalveniConnectServiceKindPolicy.matches(kind: "smb", for: .jellyfin))
        #expect(PalveniConnectServiceKindPolicy.matches(kind: "webdav", for: .webdav))
        // 走不了隧道的源不配任何服务。
        #expect(PalveniConnectServiceKindPolicy.kinds(for: .ftp).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.kinds(for: .googleDrive).isEmpty)
    }

    @Test func onlyWebSourcesChooseBetweenHTTPAndHTTPS() {
        #expect(PalveniConnectServiceKindPolicy.offersTLSChoice(for: .navidrome))
        #expect(PalveniConnectServiceKindPolicy.offersTLSChoice(for: .synology))
        #expect(!PalveniConnectServiceKindPolicy.offersTLSChoice(for: .smb))
        #expect(!PalveniConnectServiceKindPolicy.offersTLSChoice(for: .sftp))
        #expect(PalveniConnectServiceKindPolicy.defaultUsesTLS(kind: "https", for: .jellyfin))
        #expect(!PalveniConnectServiceKindPolicy.defaultUsesTLS(kind: "jellyfin", for: .jellyfin))
        #expect(!PalveniConnectServiceKindPolicy.defaultUsesTLS(kind: "https", for: .smb))
    }

    @Test func matchingServicesComeFirstAndTheRestOnlyWhenAsked() {
        let services = [("files", "smb"), ("Music", "subsonic"), ("admin", "https"), ("Archive", "nfs")]
        let matching = PalveniConnectServiceKindPolicy.arranged(
            services, for: .navidrome, showsAll: false, kind: { $0.1 }, name: { $0.0 }
        )
        #expect(matching.map(\.0) == ["admin", "Music"])
        let all = PalveniConnectServiceKindPolicy.arranged(
            services, for: .navidrome, showsAll: true, kind: { $0.1 }, name: { $0.0 }
        )
        #expect(all.map(\.0) == ["admin", "Music", "Archive", "files"])
    }

    // MARK: - 选中后写进源的绑定

    private func navidrome() -> MusicSource {
        MusicSource(
            id: "nd",
            name: "Navidrome",
            type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false),
                publicEndpoint: SourceConnectionEndpoint(host: "Music.Example.com", port: 443, useSsl: true)
            )
        )
    }

    @Test func httpsBindingsValidateAgainstTheSourcesOwnHostname() {
        let binding = PalveniConnectBinding.make(
            controlURL: "connect.example.com/", nodeID: "n1", nodeName: "Home",
            serviceID: "nd", serviceName: "Navidrome", usesTLS: true, for: navidrome()
        )
        #expect(binding.controlURL == "https://connect.example.com")
        #expect(binding.scheme == "https")
        #expect(binding.originalHost == "music.example.com")
        #expect(binding.isUsable)
        #expect(binding.refers(toNodeID: " n1", serviceID: "nd "))
        #expect(!binding.refers(toNodeID: "n1", serviceID: "other"))
    }

    @Test func cleartextAndFileProtocolBindingsCarryNoCertificateHost() {
        let plain = PalveniConnectBinding.make(
            controlURL: "https://connect.example.com", nodeID: "n1", nodeName: "Home",
            serviceID: "nd", serviceName: "Navidrome", usesTLS: false, for: navidrome()
        )
        #expect(plain.scheme == "http")
        #expect(plain.originalHost == nil)

        let smbSource = MusicSource(
            id: "smb", name: "Share", type: .smb,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "nas.local", port: 445, useSsl: false)
            )
        )
        let smb = PalveniConnectBinding.make(
            controlURL: "https://connect.example.com", nodeID: "n1", nodeName: "Home",
            serviceID: "smb", serviceName: "Files", usesTLS: true, for: smbSource
        )
        #expect(smb.scheme == "http")
        #expect(smb.originalHost == nil)
        #expect(smbSource.palveniConnect == nil)
    }

    @Test func savingFillsTheCertificateHostOnlyWhenItIsMissing() {
        let picked = PalveniConnectBinding(
            controlURL: "https://connect.example.com", nodeID: "n1", nodeName: "Home",
            serviceID: "nd", serviceName: "Navidrome", scheme: "https"
        )
        #expect(picked.fillingCertificateHost(from: navidrome()).originalHost == "music.example.com")

        var explicit = picked
        explicit.originalHost = "nas.example.org"
        #expect(explicit.fillingCertificateHost(from: navidrome()).originalHost == "nas.example.org")

        var plain = picked
        plain.scheme = "http"
        #expect(plain.fillingCertificateHost(from: navidrome()) == plain)

        let smb = MusicSource(id: "smb", name: "Share", type: .smb)
        let filled = picked.fillingCertificateHost(from: smb)
        #expect(filled.scheme == "http")
        #expect(filled.originalHost == nil)
    }

    @Test func aLocalOnlySourceFallsBackToItsLANHostname() {
        let source = MusicSource(
            id: "jf", name: "Jellyfin", type: .jellyfin,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "jellyfin.home.arpa", port: 8920, useSsl: true)
            )
        )
        let binding = PalveniConnectBinding.make(
            controlURL: "https://connect.example.com", nodeID: "n1", nodeName: "Home",
            serviceID: "jf", serviceName: "Jellyfin", usesTLS: true, for: source
        )
        #expect(binding.originalHost == "jellyfin.home.arpa")
    }

    // MARK: - 从节点服务直接新建数据源预填

    @Test func candidateTypesResolveSpecificAndGenericServices() {
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "smb", serviceName: "Files", kind: "SMB"
        ) == [.smb])
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "music", serviceName: "Navidrome", kind: "subsonic"
        ) == [.navidrome])
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "music", serviceName: "Subsonic", kind: "subsonic"
        ) == [.subsonic])
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "music", serviceName: "Music Library", kind: "subsonic"
        ) == [.navidrome, .subsonic, .airsonic, .gonic, .zspace])
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "web-1", serviceName: "Home Jellyfin", kind: "https"
        ) == [.jellyfin])
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "alist", serviceName: "AList", kind: "http"
        ) == [.openList])

        let genericWeb = PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "proxy", serviceName: "Reverse Proxy", kind: "https"
        )
        #expect(genericWeb.contains(.navidrome))
        #expect(genericWeb.contains(.jellyfin))
        #expect(genericWeb.contains(.webdav))
        #expect(!genericWeb.contains(.smb))
        #expect(!genericWeb.contains(.ugreen))
        #expect(!genericWeb.contains(.fnos))
        #expect(!genericWeb.contains(.googleDrive))

        let tvSubset = PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "proxy", serviceName: "Reverse Proxy", kind: "https",
            among: [.smb, .navidrome, .plex]
        )
        #expect(tvSubset == [.navidrome, .plex])
    }

    @Test func makePrefillProducesUsablePureTunnelBinding() {
        let webPrefill = PalveniConnectServiceKindPolicy.makePrefill(
            controlURL: "connect.example.com/",
            nodeID: "node-1",
            nodeName: "Home NAS",
            serviceID: "jf",
            serviceName: "Jellyfin",
            serviceKind: "https",
            sourceType: .jellyfin
        )
        #expect(webPrefill.name == "Home NAS · Jellyfin")
        #expect(webPrefill.binding.controlURL == "https://connect.example.com")
        #expect(webPrefill.binding.scheme == "https")
        #expect(webPrefill.binding.isUsable)

        let emptyReading = SourceAddressFormPolicy.read([.init()], sourceType: webPrefill.sourceType)
        #expect(!emptyReading.isSubmittable)
        #expect(emptyReading.isSubmittable(hasUsablePalveniConnect: webPrefill.binding.isUsable))

        let smbPrefill = PalveniConnectServiceKindPolicy.makePrefill(
            controlURL: "https://connect.example.com",
            nodeID: "node-1",
            nodeName: "Home NAS",
            serviceID: "smb",
            serviceName: "Home NAS",
            serviceKind: "https",
            sourceType: .smb
        )
        #expect(smbPrefill.name == "Home NAS")
        #expect(smbPrefill.binding.scheme == "http")
    }

    @Test func nonMusicServicesAreExcludedFromCandidateTypes() {
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "fnvideo", serviceName: "飞牛影视", kind: "http"
        ).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "fnvideo", serviceName: "飞牛影视", kind: "fnvideo"
        ).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "immich", serviceName: "Immich", kind: "http"
        ).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "immich", serviceName: "Immich", kind: "immich"
        ).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "komga", serviceName: "Komga", kind: "http"
        ).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "komga", serviceName: "Komga", kind: "komga"
        ).isEmpty)
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "fnmusic", serviceName: "飞牛音乐", kind: "http"
        ) == [.fnMusic])
        #expect(PalveniConnectServiceKindPolicy.candidateTypes(
            serviceID: "fnos-audio", serviceName: "飞牛音乐", kind: "fnos"
        ) == [.fnMusic])
    }

    @Test func deviceScopeSyncSendsExpectedRequestAndHandlesStatuses() async {
        final class StubURLProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    let (status, data) = try Self.handler!(request)
                    let resp = HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)

        nonisolated(unsafe) var capturedURL: String?
        nonisolated(unsafe) var capturedMethod: String?
        nonisolated(unsafe) var capturedAuth: String?
        StubURLProtocol.handler = { req in
            capturedURL = req.url?.absoluteString
            capturedMethod = req.httpMethod
            capturedAuth = req.value(forHTTPHeaderField: "Authorization")
            return (200, Data("{}".utf8))
        }
        let ok200 = await PalveniConnectDeviceScopeAPI.syncScopes(
            ["app:primuse"],
            controlURL: "https://connect.example.com/",
            deviceID: "d_123",
            sessionToken: "pcs_secret",
            session: session
        )
        #expect(ok200)
        #expect(capturedURL == "https://connect.example.com/v1/devices/d_123/scopes")
        #expect(capturedMethod == "PUT")
        #expect(capturedAuth == "Bearer pcs_secret")

        StubURLProtocol.handler = { _ in (404, Data()) }
        #expect(await PalveniConnectDeviceScopeAPI.syncScopes(
            ["app:primuse"], controlURL: "https://connect.example.com",
            deviceID: "d_123", sessionToken: "pcs_secret", session: session
        ))

        StubURLProtocol.handler = { _ in (500, Data()) }
        #expect(!(await PalveniConnectDeviceScopeAPI.syncScopes(
            ["app:primuse"], controlURL: "https://connect.example.com",
            deviceID: "d_123", sessionToken: "pcs_secret", session: session
        )))
    }
}
