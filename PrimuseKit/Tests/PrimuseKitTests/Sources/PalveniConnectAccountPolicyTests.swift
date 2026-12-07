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
}
