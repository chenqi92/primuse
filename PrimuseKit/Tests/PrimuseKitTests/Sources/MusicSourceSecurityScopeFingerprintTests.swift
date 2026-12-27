import Foundation
import Testing
@testable import PrimuseKit

struct MusicSourceSecurityScopeFingerprintTests {
    @Test func reorderedDirectorySelectionsKeepTheSameContentScope() {
        let source = MusicSource(id: "baidu-order", name: "Baidu", type: .baiduPan,
                                 extraConfig: "[\"/Music/A\",\"/Music/B\"]")
        var remote = source
        remote.extraConfig = "[ \"/Music/B\", \"/Music/A\", \"/Music/A\" ]"
        remote.modifiedAt = source.modifiedAt.addingTimeInterval(60)
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: source, current: remote))
        remote.extraConfig = "[\"/Music/A\"]"
        #expect(!SourceScanContentScopePolicy.contentUnchanged(previous: source, current: remote))
    }

    @Test func displayAndDevicePreferencesKeepBaiduContentScope() {
        let source = MusicSource(id: "baidu", name: "Baidu", type: .baiduPan,
                                 extraConfig: "[\"/Music\"]", cloudAccountID: "account")
        var edited = source
        edited.scannedDirectoryDisplayNames = ["/Music": "Music on another device"]
        edited.isEnabled = false
        edited.autoConnect.toggle()
        edited.rememberDevice.toggle()
        edited.modifiedAt = source.modifiedAt.addingTimeInterval(60)
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: source, current: edited))
        edited.cloudAccountID = "different-account"
        #expect(!SourceScanContentScopePolicy.contentUnchanged(previous: source, current: edited))
        edited = source
        edited.extraConfig = "[\"/Other\"]"
        #expect(!SourceScanContentScopePolicy.contentUnchanged(previous: source, current: edited))
    }

    @Test func credentialRevisionChangesSecurityScopeWithoutCredentialMaterial() {
        let source = makeSource()

        let first = MusicSourceSecurityScopeFingerprint.make(
            for: source,
            revision: 41
        )
        let repeated = MusicSourceSecurityScopeFingerprint.make(
            for: source,
            revision: 41
        )
        let rotated = MusicSourceSecurityScopeFingerprint.make(
            for: source,
            revision: 42
        )

        #expect(first == repeated)
        #expect(first != rotated)
        #expect(first.count == 64)
        #expect(first == "87a60ac7fb36c8fe135bf731c75f7a81da47515974b63eea1e3f47cb6e28eb95")
    }

    @Test func rememberedFingerprintFollowsEditsToTheSameSource() {
        let source = makeSource()
        var edited = source
        edited.host = "replacement.example.com"

        let original = MusicSourceSecurityScopeFingerprint.make(for: source, revision: 7)
        let afterEdit = MusicSourceSecurityScopeFingerprint.make(for: edited, revision: 7)

        #expect(original != afterEdit)
        #expect(MusicSourceSecurityScopeFingerprint.make(for: source, revision: 7) == original)
        #expect(MusicSourceSecurityScopeFingerprint.make(for: edited, revision: 7) == afterEdit)
        #expect(MusicSourceSecurityScopeFingerprint.make(for: edited, revision: 8) != afterEdit)
    }

    @Test func displayAndScanStateDoNotInvalidateSecurityScope() {
        let source = makeSource()
        var presentationUpdate = source
        presentationUpdate.name = "Renamed source"
        presentationUpdate.songCount = 9_999
        presentationUpdate.lastScannedAt = Date(timeIntervalSince1970: 2_000)
        presentationUpdate.modifiedAt = Date(timeIntervalSince1970: 3_000)

        #expect(
            MusicSourceSecurityScopeFingerprint.make(for: source, revision: 7)
                == MusicSourceSecurityScopeFingerprint.make(
                    for: presentationUpdate,
                    revision: 7
                )
        )
    }

    @Test func sourceAccountEndpointAndFailClosedEpochChangeSecurityScope() {
        let source = makeSource()
        let original = MusicSourceSecurityScopeFingerprint.make(
            for: source,
            revision: 7
        )
        var moved = source
        moved.host = "replacement.example.com"
        var differentAccount = source
        differentAccount.username = "another-user"
        var differentSource = source
        differentSource.id = "replacement-source"

        #expect(original != MusicSourceSecurityScopeFingerprint.make(for: moved, revision: 7))
        #expect(
            original != MusicSourceSecurityScopeFingerprint.make(
                for: differentAccount,
                revision: 7
            )
        )
        #expect(
            original != MusicSourceSecurityScopeFingerprint.make(
                for: differentSource,
                revision: 7
            )
        )
        #expect(
            MusicSourceSecurityScopeFingerprint.make(
                for: source,
                revisionIdentity: "unavailable-process-a"
            ) != MusicSourceSecurityScopeFingerprint.make(
                for: source,
                revisionIdentity: "unavailable-process-b"
            )
        )
    }

    @Test func addingAnAlternateAddressKeepsTheCredentialScope() {
        let source = makeSynologySource()
        var withPublicAddress = source
        withPublicAddress.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(
                host: "192.168.0.50",
                port: 5_001,
                useSsl: true,
                pathPrefix: "/music"
            ),
            publicEndpoint: SourceConnectionEndpoint(
                host: "nas.example.cn",
                port: 5_001,
                useSsl: true,
                pathPrefix: "/music"
            )
        )

        // The full scope still moves: the connector must be rebuilt.
        #expect(
            MusicSourceSecurityScopeFingerprint.make(for: source, revision: 3)
                != MusicSourceSecurityScopeFingerprint.make(
                    for: withPublicAddress,
                    revision: 3
                )
        )
        // The credential scope does not: the cached bytes stay trusted.
        #expect(
            MusicSourceSecurityScopeFingerprint.credentialScoped(
                for: source,
                revisionIdentity: "3"
            ) == MusicSourceSecurityScopeFingerprint.credentialScoped(
                for: withPublicAddress,
                revisionIdentity: "3"
            )
        )
    }

    @Test func credentialScopeStillTracksAccountContentRootAndEpoch() {
        let source = makeSynologySource()
        let original = MusicSourceSecurityScopeFingerprint.credentialScoped(
            for: source,
            revisionIdentity: "3"
        )

        var rotatedCredential = source
        rotatedCredential.username = "another-user"
        let webDAV = makeWebDAVSource()
        var movedContentRoot = webDAV
        movedContentRoot.basePath = "/other-music"

        #expect(original != MusicSourceSecurityScopeFingerprint.credentialScoped(
            for: rotatedCredential,
            revisionIdentity: "3"
        ))
        #expect(MusicSourceSecurityScopeFingerprint.credentialScoped(
            for: webDAV,
            revisionIdentity: "3"
        ) != MusicSourceSecurityScopeFingerprint.credentialScoped(
            for: movedContentRoot,
            revisionIdentity: "3"
        ))
        #expect(original != MusicSourceSecurityScopeFingerprint.credentialScoped(
            for: source,
            revisionIdentity: "4"
        ))
    }

    @Test func selectingOrEditingAnAdditionalWebDAVRouteKeepsTheCatalogAndRebuildsTheConnector() {
        let routeID = UUID()
        var automatic = makeWebDAVSource()
        automatic.connectionConfiguration = .init(
            localEndpoint: .init(host: "192.168.0.50", port: 5006, useSsl: true, pathPrefix: "/music"),
            additionalEndpoints: [
                .init(id: routeID, endpoint: .init(host: "edge.example.com", port: 443, useSsl: true, pathPrefix: "/dav/proxy")),
            ]
        )
        var fixed = automatic
        fixed.connectionConfiguration?.selectedRoute = .alternative(routeID)
        fixed = fixed.projectingPreferredConnectionForLegacy()
        #expect(fixed.basePath == "/dav/proxy")
        var edited = fixed
        edited.connectionConfiguration?.additionalEndpoints[0].endpoint.port = 8443
        edited = edited.projectingPreferredConnectionForLegacy()

        let sources = [automatic, fixed, edited]
        let connectorScopes = sources.map { MusicSourceSecurityScopeFingerprint.make(for: $0, revision: 3) }
        #expect(Set(connectorScopes).count == 3)
        let credentialScopes = sources.map { MusicSourceSecurityScopeFingerprint.credentialScoped(for: $0, revisionIdentity: "3") }
        #expect(Set(credentialScopes).count == 1)
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: automatic, current: fixed))
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: fixed, current: edited))
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: edited, current: automatic))

        // 只换了走哪条线路(连同旧版投影字段)和名称: 扫描检查点可以接着用;改了地址就不行。
        var renamed = fixed
        renamed.name = "Renamed"
        renamed.modifiedAt = fixed.modifiedAt.addingTimeInterval(5)
        #expect(SourceScanContentScopePolicy.onlyRouteChoiceChanged(previous: automatic, current: fixed))
        #expect(SourceScanContentScopePolicy.onlyRouteChoiceChanged(previous: fixed, current: renamed))
        #expect(!SourceScanContentScopePolicy.onlyRouteChoiceChanged(previous: fixed, current: edited))
        var disabled = fixed
        disabled.isEnabled = false
        #expect(!SourceScanContentScopePolicy.onlyRouteChoiceChanged(previous: fixed, current: disabled))
    }

    @Test func credentialScopeRejectsAnAlternateAddressServingAnotherContentRoot() {
        // WebDAV 的路径就是目录：换了前缀就是换了一份内容。
        let source = makeWebDAVSource()
        var repointed = source
        repointed.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(
                host: "192.168.0.50",
                port: 5_006,
                useSsl: true,
                pathPrefix: "/archive"
            ),
            publicEndpoint: SourceConnectionEndpoint(
                host: "nas.example.cn",
                port: 5_006,
                useSsl: true,
                pathPrefix: "/archive"
            )
        )

        #expect(
            MusicSourceSecurityScopeFingerprint.credentialScoped(
                for: source,
                revisionIdentity: "3"
            ) != MusicSourceSecurityScopeFingerprint.credentialScoped(
                for: repointed,
                revisionIdentity: "3"
            )
        )
    }

    @Test func serverAPIPathPrefixIsARouteNotAContentRoot() {
        // 群晖：从带反向代理前缀的地址换成只用 QuickConnect ID，还是同一个账号。
        let proxied = MusicSource(
            id: "synology-source",
            name: "NAS",
            type: .synology,
            connectionConfiguration: SourceConnectionConfiguration(
                publicEndpoint: SourceConnectionEndpoint(
                    host: "nas.example.cn",
                    port: 443,
                    useSsl: true,
                    pathPrefix: "/nas"
                )
            ),
            username: "listener"
        )
        var quickConnectOnly = proxied
        quickConnectOnly.connectionConfiguration = SourceConnectionConfiguration(
            remoteAccessMode: .vendor,
            vendorIdentifier: "my-nas"
        )
        var withLAN = proxied
        withLAN.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.0.50", port: 5_001, useSsl: true),
            publicEndpoint: proxied.connectionConfiguration?.publicEndpoint
        )
        for edited in [quickConnectOnly, withLAN] {
            #expect(
                MusicSourceScopeFingerprint.credentialScope(for: proxied)
                    == MusicSourceScopeFingerprint.credentialScope(for: edited)
            )
            #expect(SourceScanContentScopePolicy.contentUnchanged(previous: proxied, current: edited))
        }

        // Navidrome：反向代理的子路径改了也只是换线路。
        let navidrome = MusicSource(
            id: "navidrome-source",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            port: 443,
            useSsl: true,
            username: "listener",
            basePath: "/navidrome"
        )
        var movedProxyPath = navidrome
        movedProxyPath.basePath = "/music"
        #expect(
            MusicSourceScopeFingerprint.credentialScope(for: navidrome)
                == MusicSourceScopeFingerprint.credentialScope(for: movedProxyPath)
        )
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: navidrome, current: movedProxyPath))
    }

    @Test func routeAndNameEditsKeepTheScannedContent() {
        let source = makeSynologySource()
        var withPublicAddress = source
        withPublicAddress.name = "NAS (anywhere)"
        withPublicAddress.connectionConfiguration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(
                host: "192.168.0.50",
                port: 5_001,
                useSsl: true,
                pathPrefix: "/music"
            ),
            publicEndpoint: SourceConnectionEndpoint(
                host: "nas.example.cn",
                port: 5_001,
                useSsl: true,
                pathPrefix: "/music"
            )
        )
        withPublicAddress.modifiedAt = source.modifiedAt.addingTimeInterval(60)
        withPublicAddress.songCount = 4_375
        #expect(SourceScanContentScopePolicy.contentUnchanged(
            previous: source,
            current: withPublicAddress
        ))

        var movedHost = source
        movedHost.host = "192.168.0.51"
        movedHost.port = 5_000
        movedHost.useSsl = false
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: source, current: movedHost))
    }

    /// 公网 WebDAV 经反向代理多一段路径,后来加的内网地址没有:读到的还是同一批文件。
    /// 原来那条地址的目录也改了,就没有一条还指着扫过的那个文件夹。
    @Test func addingAWebDAVAddressWithAnotherPathKeepsTheScannedContent() {
        func source(lan: String? = nil, public publicPath: String?) -> MusicSource {
            MusicSource(
                id: "webdav-routes", name: "NAS", type: .webdav,
                connectionConfiguration: SourceConnectionConfiguration(
                    localEndpoint: lan.map {
                        SourceConnectionEndpoint(host: "192.168.0.50", port: 5_005, useSsl: false, pathPrefix: $0)
                    },
                    publicEndpoint: publicPath.map {
                        SourceConnectionEndpoint(host: "nas.example.com", port: 443, useSsl: true, pathPrefix: $0)
                    }
                ),
                username: "listener"
            )
        }
        let publicOnly = source(public: "/proxy/dav")
        let both = source(lan: "/dav", public: "/proxy/dav")
        for (previous, current) in [(publicOnly, both), (both, publicOnly), (both, source(lan: "/dav", public: nil))] {
            #expect(MusicSourceScopeFingerprint.sharesCredentialScope(previous: previous, current: current))
            #expect(SourceScanContentScopePolicy.contentUnchanged(previous: previous, current: current))
        }
        #expect(!SourceScanContentScopePolicy.contentUnchanged(
            previous: publicOnly, current: source(lan: "/dav", public: "/other")
        ))
        var otherAccount = both
        otherAccount.username = "another-listener"
        #expect(!MusicSourceScopeFingerprint.sharesCredentialScope(previous: publicOnly, current: otherAccount))
    }

    @Test func contentEditsStillInvalidateTheScannedContent() {
        let source = makeSynologySource()
        var otherAccount = source
        otherAccount.username = "another-listener"
        var otherRoot = makeWebDAVSource()
        otherRoot.basePath = "/video"
        var otherDirectories = source
        otherDirectories.extraConfig = MusicSource.encodeScannedDirectories(
            ["/music/Other"],
            into: source.extraConfig,
            type: source.type
        )
        var disabled = source
        disabled.isEnabled = false
        var newDevice = source
        newDevice.deviceId = "trusted-device"
        var deleted = source
        deleted.isDeleted = true
        var otherSource = source
        otherSource.id = "another-source"

        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: source, current: disabled))
        for edited in [otherAccount, otherDirectories, newDevice, deleted, otherSource] {
            #expect(!SourceScanContentScopePolicy.contentUnchanged(previous: source, current: edited))
        }
        #expect(!SourceScanContentScopePolicy.contentUnchanged(
            previous: makeWebDAVSource(),
            current: otherRoot
        ))
    }

    private func makeWebDAVSource() -> MusicSource {
        MusicSource(
            id: "webdav-source",
            name: "WebDAV",
            type: .webdav,
            host: "192.168.0.50",
            port: 5_006,
            useSsl: true,
            username: "listener",
            basePath: "/music"
        )
    }

    private func makeSynologySource() -> MusicSource {
        MusicSource(
            id: "synology-source",
            name: "NAS",
            type: .synology,
            host: "192.168.0.50",
            port: 5_001,
            useSsl: true,
            username: "listener",
            basePath: "/music"
        )
    }

    private func makeSource() -> MusicSource {
        MusicSource(
            id: "security-source",
            name: "Navidrome",
            type: .navidrome,
            host: "music.example.com",
            port: 4_533,
            useSsl: true,
            username: "listener",
            basePath: "/music"
        )
    }
}
