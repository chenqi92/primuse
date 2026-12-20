import Foundation
import Testing
@testable import PrimuseKit

struct MusicSourcePalveniConnectTests {
    private static let binding = PalveniConnectBinding(
        controlURL: "https://connect.example.com",
        nodeID: "node-1",
        nodeName: "Home NAS",
        serviceID: "navidrome",
        serviceName: "Navidrome",
        scheme: "https",
        originalHost: "music.example.com"
    )
    private static let routeID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    private func navidrome(
        binding: PalveniConnectBinding? = MusicSourcePalveniConnectTests.binding,
        selectedRoute: SourceConnectionCandidateKind? = nil
    ) -> MusicSource {
        MusicSource(
            id: "palveni-navidrome",
            name: "Navidrome",
            type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(
                    host: "192.168.1.10", port: 4533, useSsl: false, pathPrefix: "/music"
                ),
                publicEndpoint: SourceConnectionEndpoint(
                    host: "music.example.com", port: 443, useSsl: true, pathPrefix: "/proxy"
                ),
                additionalEndpoints: [
                    SourceConnectionAlternative(
                        id: Self.routeID,
                        endpoint: SourceConnectionEndpoint(host: "100.64.0.10", port: 4533, useSsl: false)
                    ),
                ],
                selectedRoute: selectedRoute
            ),
            palveniConnect: binding,
            username: "listener"
        )
    }

    private var tunnel: SourceConnectionCandidate { SourceConnectionCandidate(kind: .palveniConnect) }

    // MARK: - 编解码

    @Test func jsonFromAnOlderBuildHasNoBinding() throws {
        let json = """
        {"id":"old","name":"Old NAS","type":"navidrome","host":"192.168.1.10","port":4533,"useSsl":false,
         "authType":"password","autoConnect":false,"rememberDevice":false,"isEnabled":true,"songCount":12}
        """
        let decoded = try JSONDecoder().decode(MusicSource.self, from: Data(json.utf8))
        #expect(decoded.palveniConnect == nil)
        #expect(decoded.connectionCandidates.map(\.kind) == [.localAddress])

        let object = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(navidrome(binding: nil))) as? [String: Any]
        )
        #expect(object["palveniConnect"] == nil)
    }

    @Test func bindingRoundTripsThroughTheSourceJSON() throws {
        let source = navidrome()
        let decoded = try JSONDecoder().decode(MusicSource.self, from: JSONEncoder().encode(source))
        #expect(decoded.palveniConnect == Self.binding)
        #expect(decoded.connectionConfiguration == source.connectionConfiguration)
        #expect(decoded.connectionCandidates == source.connectionCandidates)
    }

    @Test func jsonFromANewerBuildWithExtraBindingFieldsStillDecodes() throws {
        var object = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(navidrome())) as? [String: Any]
        )
        var binding = try #require(object["palveniConnect"] as? [String: Any])
        binding["relayPolicy"] = ["mode": "never"]
        binding["pinnedPort"] = 4533
        object["palveniConnect"] = binding
        object["someFutureSourceField"] = true
        let decoded = try JSONDecoder().decode(
            MusicSource.self, from: try JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.palveniConnect == Self.binding)
    }

    @Test func anUnreadableBindingDropsOnlyTheBinding() throws {
        var object = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(navidrome())) as? [String: Any]
        )
        let malformed: [String: Any] = ["nodeID": 42, "scheme": ["https"]]
        object["palveniConnect"] = malformed
        let decoded = try JSONDecoder().decode(
            MusicSource.self, from: try JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.palveniConnect == nil)
        #expect(decoded.username == "listener")
        #expect(decoded.connectionConfiguration == navidrome().connectionConfiguration)
    }

    // MARK: - 候选

    @Test func tunnelComesAfterEveryStoredRoute() throws {
        let source = navidrome()
        #expect(source.connectionCandidates.map(\.kind)
            == [.localAddress, .publicAddress, .alternative(Self.routeID), .palveniConnect])
        #expect(source.configuredConnectionCandidates.map(\.kind) == source.connectionCandidates.map(\.kind))
        #expect(source.diagnosticConnectionCandidates.map(\.kind) == source.connectionCandidates.map(\.kind))
        let candidate = try #require(source.connectionCandidates.last)
        #expect(candidate.endpoint == nil)
        #expect(candidate.vendorIdentifier == nil)
        #expect(candidate.id == "palveniConnect")
    }

    @Test func tunnelComesAfterTheVendorRoute() {
        let source = MusicSource(
            name: "DSM",
            type: .synology,
            synologyConnectionMode: .quickConnect,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.5", port: 5001, useSsl: true),
                remoteAccessMode: .vendor,
                vendorIdentifier: "family-nas"
            ),
            palveniConnect: Self.binding
        )
        #expect(source.connectionCandidates.map(\.kind) == [.localAddress, .vendorRemote, .palveniConnect])
    }

    @Test func sourcesWithoutAUsableBindingKeepTheirRoutes() {
        let expected: [SourceConnectionCandidateKind] = [.localAddress, .publicAddress, .alternative(Self.routeID)]
        #expect(navidrome(binding: nil).connectionCandidates.map(\.kind) == expected)

        var incomplete = Self.binding
        incomplete.serviceID = " "
        #expect(navidrome(binding: incomplete).connectionCandidates.map(\.kind) == expected)

        var unsupportedScheme = Self.binding
        unsupportedScheme.scheme = "smb"
        #expect(navidrome(binding: unsupportedScheme).connectionCandidates.map(\.kind) == expected)
    }

    @Test func onlySinglePortProtocolsUseTheTunnel() {
        func kinds(_ type: MusicSourceType, nfsVersion: NFSVersion? = nil) -> [SourceConnectionCandidateKind] {
            MusicSource(
                name: type.rawValue,
                type: type,
                host: "192.168.1.10",
                palveniConnect: MusicSourcePalveniConnectTests.binding,
                nfsVersion: nfsVersion
            ).connectionCandidates.map(\.kind)
        }
        #expect(kinds(.smb).last == .palveniConnect)
        #expect(kinds(.sftp).last == .palveniConnect)
        #expect(kinds(.webdav).last == .palveniConnect)
        #expect(kinds(.nfs, nfsVersion: .v4).last == .palveniConnect)
        #expect(kinds(.nfs).last == .palveniConnect)
        #expect(!kinds(.nfs, nfsVersion: .v3).contains(.palveniConnect))
        #expect(!kinds(.ftp).contains(.palveniConnect))
        #expect(kinds(.googleDrive).isEmpty)
    }

    @Test func aSourceReachableOnlyThroughTheTunnelHasOneCandidate() {
        let source = MusicSource(
            name: "Remote only",
            type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(),
            palveniConnect: Self.binding
        )
        #expect(source.connectionCandidates == [tunnel])
        // 写回旧字段时不投影隧道:没有可存的线路就原样保留。
        #expect(source.projectingPreferredConnectionForLegacy() == source)
    }

    @Test func accessDependsOnTheLastLoadedServiceListForThisServer() {
        let binding = Self.binding
        func reachable(_ services: [String: Set<String>]?, server: String? = "connect.example.com") -> Bool {
            PalveniConnectRouteAvailability(signedInServer: server, onlineServices: services).mayReach(binding)
        }
        #expect(reachable(nil))
        #expect(!reachable([:]))
        #expect(!reachable(["node-2": ["navidrome"]]))
        #expect(!reachable(["node-1": ["video"]]))
        #expect(reachable(["node-1": ["navidrome", "video"]]))
        #expect(!reachable(["node-1": ["navidrome"]], server: "other.example.com"))
        #expect(!reachable(nil, server: nil))
    }

    @Test func revokedTunnelOnlyRulesOutRoutesThatRequireIt() async {
        func unreachable(_ candidates: [SourceConnectionCandidate], granted: Bool = false,
                         publicRouteWorks: Bool = false) async -> Bool {
            await SourceNetworkFailurePolicy.allRoutesAreUnreachable(
                candidates, palveniConnectAvailable: granted, localRouteBackedOff: false
            ) { endpoint in
                if publicRouteWorks && endpoint.host == "music.example.com" { return }
                throw URLError(.cannotConnectToHost)
            }
        }
        let source = MusicSource(
            name: "WebDAV", type: .webdav, connectionConfiguration: .init(), palveniConnect: Self.binding
        )
        #expect(await unreachable(source.connectionCandidates, granted: true) == false)
        #expect(await unreachable(source.connectionCandidates))
        #expect(await unreachable(navidrome().connectionCandidates))
        #expect(await unreachable(navidrome().connectionCandidates, publicRouteWorks: true) == false)
        #expect(await unreachable(navidrome(selectedRoute: .palveniConnect).connectionCandidates, publicRouteWorks: true))
        #expect(await unreachable([tunnel, .init(kind: .vendorRemote)]) == false)
        #expect(await unreachable([]) == false)
    }

    @Test func aManualSelectionLeavesTheTunnelOut() {
        let source = navidrome(selectedRoute: .localAddress)
        #expect(source.connectionCandidates.map(\.kind) == [.localAddress])
        #expect(source.diagnosticConnectionCandidates.map(\.kind) == [.localAddress])
        #expect(source.configuredConnectionCandidates.last?.kind == .palveniConnect)
    }

    @Test func legacyProjectionStillMirrorsTheFirstStoredRoute() {
        let projected = navidrome().projectingPreferredConnectionForLegacy()
        #expect(projected.host == "192.168.1.10")
        #expect(projected.port == 4533)
        #expect(projected.basePath == "/music")
        #expect(projected.palveniConnect == Self.binding)
    }

    // MARK: - 不写盘

    @Test func manualTunnelSelectionPersistsSafelyWithoutBreakingOlderClients() throws {
        #expect(SourceConnectionConfiguration(selectedRoute: .palveniConnect).selectedRoute == .palveniConnect)

        var configuration = SourceConnectionConfiguration(selectedRoute: .localAddress)
        configuration.selectedRoute = .palveniConnect
        #expect(configuration.selectedRoute == .palveniConnect)
        #expect(configuration.effectiveSelectedRoute == .palveniConnect)
        let encoded = try JSONEncoder().encode(configuration)
        let object = try #require(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        // 旧版客户端严格解码 selectedRoute 枚举：该字段绝不能写入 "palveniConnect"。
        #expect(object["selectedRoute"] == nil)
        #expect(object["selectsPalveniConnect"] as? Bool == true)

        let decoded = try JSONDecoder().decode(SourceConnectionConfiguration.self, from: encoded)
        #expect(decoded.selectedRoute == .palveniConnect)
        #expect(decoded.effectiveSelectedRoute == .palveniConnect)

        // 手选 Palveni Connect 后，候选列表只剩隧道；若日后解绑隧道，则自动退回其余线路而非空列表。
        var pinned = navidrome(selectedRoute: .palveniConnect)
        #expect(pinned.connectionCandidates.map(\.kind) == [.palveniConnect])
        #expect(pinned.diagnosticConnectionCandidates.map(\.kind) == [.palveniConnect])
        pinned.palveniConnect = nil
        #expect(pinned.connectionCandidates.map(\.kind) == [.localAddress, .publicAddress, .alternative(Self.routeID)])

        configuration.selectedRoute = .alternative(Self.routeID)
        let alternative = try JSONDecoder().decode(
            SourceConnectionConfiguration.self, from: JSONEncoder().encode(configuration)
        )
        #expect(alternative.selectedRoute == .alternative(Self.routeID))
    }

    @Test func aStoredTunnelSelectionDecodesAsAutomatic() throws {
        let json = #"{"remoteAccessMode":"direct","selectedRoute":"palveniConnect"}"#
        let decoded = try JSONDecoder().decode(SourceConnectionConfiguration.self, from: Data(json.utf8))
        #expect(decoded.selectedRoute == nil)
    }

    @Test func whatThisBuildWritesStillDecodesWithTheOlderStrictKinds() throws {
        var configuration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false)
        )
        configuration.selectedRoute = .palveniConnect
        let older = try JSONDecoder().decode(
            OlderConfiguration.self, from: JSONEncoder().encode(configuration)
        )
        #expect(older.selectedRoute == nil)

        configuration.selectedRoute = .localAddress
        let selected = try JSONDecoder().decode(
            OlderConfiguration.self, from: JSONEncoder().encode(configuration)
        )
        #expect(selected.selectedRoute == .localAddress)
    }

    @Test func draftRowsNeverWriteTheTunnel() throws {
        var row = AddSourceDraft.AddressRow(
            address: "192.168.1.10",
            portText: "",
            transport: "automatic",
            showsAdvancedOptions: false,
            treatDotlessTokenAsHostname: false,
            savedRoute: .palveniConnect
        )
        #expect(row.savedRoute == nil)
        row.savedRoute = .localAddress
        row.savedRoute = .palveniConnect
        #expect(row.savedRoute == nil)

        // 即使读进来一个(本不该存在的)隧道线路,写回去时也记成自动。
        let foreign = #"""
        {"address":"192.168.1.10","portText":"","transport":"automatic","showsAdvancedOptions":false,
         "treatDotlessTokenAsHostname":false,"savedRoute":"palveniConnect"}
        """#
        let decoded = try JSONDecoder().decode(AddSourceDraft.AddressRow.self, from: Data(foreign.utf8))
        let object = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(decoded)) as? [String: Any]
        )
        #expect(object["savedRoute"] == nil)
        let older = try JSONDecoder().decode(OlderAddressRow.self, from: JSONEncoder().encode(decoded))
        #expect(older.savedRoute == nil)

        row.id = Self.routeID
        row.savedRoute = .alternative(Self.routeID)
        let restored = try JSONDecoder().decode(AddSourceDraft.AddressRow.self, from: JSONEncoder().encode(row))
        #expect(restored == row)
    }

    @Test func kindPersistenceAndProbeRules() {
        #expect(SourceConnectionCandidateKind(rawValue: "palveniConnect") == .palveniConnect)
        #expect(SourceConnectionCandidateKind.palveniConnect.rawValue == "palveniConnect")
        #expect(!SourceConnectionCandidateKind.palveniConnect.isPersistable)
        #expect(SourceConnectionCandidateKind.palveniConnect.persistableRoute == nil)
        #expect(SourceConnectionCandidateKind.localAddress.persistableRoute == .localAddress)
        #expect(SourceConnectionCandidateKind.alternative(Self.routeID).isPersistable)
        #expect(SourceConnectionCandidateKind.palveniConnect.skipsTCPReachabilityProbe)
        #expect(SourceConnectionCandidateKind.vendorRemote.skipsTCPReachabilityProbe)
        #expect(!SourceConnectionCandidateKind.localAddress.skipsTCPReachabilityProbe)
        #expect(!SourceConnectionCandidateKind.publicAddress.skipsTCPReachabilityProbe)
    }

    // MARK: - 解析端口

    @Test func resolvedCopyUsesTheLoopbackPortAndKeepsEverythingElse() throws {
        let source = navidrome()
        let resolved = try #require(source.resolvingPalveniConnect(port: 50_123))
        #expect(resolved.host == PalveniConnectBinding.loopbackHost)
        #expect(resolved.port == 50_123)
        #expect(resolved.useSsl)
        #expect(resolved.basePath == "/music")
        #expect(resolved.alternateTLSValidationHostname == "music.example.com")
        #expect(resolved.connectionConfiguration == source.connectionConfiguration)
        #expect(resolved.palveniConnect == Self.binding)
        #expect(resolved.username == "listener")
        #expect(resolved.connectionCandidates == source.connectionCandidates)
    }

    @Test func cleartextTunnelHasNoCertificateIdentity() throws {
        var plain = Self.binding
        plain.scheme = "http"
        let resolved = try #require(navidrome(binding: plain).resolvingPalveniConnect(port: 50_123))
        #expect(!resolved.useSsl)
        #expect(resolved.alternateTLSValidationHostname == nil)

        var noHost = Self.binding
        noHost.originalHost = nil
        let unnamed = try #require(navidrome(binding: noHost).resolvingPalveniConnect(port: 50_123))
        #expect(unnamed.useSsl)
        #expect(unnamed.alternateTLSValidationHostname == nil)
    }

    @Test func resolvingRefusesWhatCannotBeReachedThroughTheTunnel() {
        #expect(navidrome().resolvingPalveniConnect(port: 0) == nil)
        #expect(navidrome(binding: nil).resolvingPalveniConnect(port: 50_123) == nil)
        let ftp = MusicSource(name: "FTP", type: .ftp, host: "192.168.1.10", palveniConnect: Self.binding)
        #expect(ftp.resolvingPalveniConnect(port: 50_123) == nil)
        let nfs3 = MusicSource(
            name: "NFS", type: .nfs, host: "192.168.1.10", palveniConnect: Self.binding, nfsVersion: .v3
        )
        #expect(nfs3.resolvingPalveniConnect(port: 50_123) == nil)
    }

    @Test func vendorAndProtocolSpecificFieldsFollowTheTunnel() throws {
        let synology = MusicSource(
            name: "DSM",
            type: .synology,
            synologyConnectionMode: .quickConnect,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.5", port: 5001, useSsl: true),
                remoteAccessMode: .vendor,
                vendorIdentifier: "family-nas"
            ),
            palveniConnect: Self.binding
        )
        let dsm = try #require(synology.resolvingPalveniConnect(port: 41_000))
        #expect(dsm.host == PalveniConnectBinding.loopbackHost)
        #expect(dsm.port == 41_000)
        #expect(dsm.synologyConnectionMode == .address)

        var plain = Self.binding
        plain.scheme = "http"
        let nfs = MusicSource(
            name: "NFS", type: .nfs, host: "192.168.1.10", palveniConnect: plain,
            exportPath: "/volume1/music", nfsVersion: .auto
        )
        let tunnelled = try #require(nfs.resolvingPalveniConnect(port: 42_049))
        #expect(tunnelled.nfsVersion == .v4)
        #expect(tunnelled.exportPath == "/volume1/music")
        #expect(tunnelled.port == 42_049)
    }

    @Test func pathPrefixFallsBackToThePublicEndpoint() throws {
        var plain = Self.binding
        plain.scheme = "http"
        let webdav = MusicSource(
            name: "DAV",
            type: .webdav,
            connectionConfiguration: SourceConnectionConfiguration(
                publicEndpoint: SourceConnectionEndpoint(
                    host: "dav.example.com", port: 443, useSsl: true, pathPrefix: "/dav/music"
                )
            ),
            palveniConnect: plain
        )
        let resolved = try #require(webdav.resolvingPalveniConnect(port: 48_080))
        #expect(resolved.basePath == "/dav/music")

        let legacy = MusicSource(
            name: "Legacy DAV", type: .webdav, host: "192.168.1.20", port: 5005, useSsl: false,
            palveniConnect: plain, basePath: "/library"
        )
        let resolvedLegacy = try #require(legacy.resolvingPalveniConnect(port: 48_080))
        #expect(resolvedLegacy.basePath == "/library")
        #expect(resolvedLegacy.connectionConfiguration == nil)
    }

    @Test func applyingAnUnresolvedTunnelReachesNothing() {
        let source = navidrome()
        let projected = source.applyingConnectionCandidate(tunnel)
        #expect(projected.host == nil)
        #expect(projected.alternateTLSValidationHostname == nil)
        #expect(projected.connectionConfiguration == source.connectionConfiguration)

        let quickConnect = MusicSource(
            name: "DSM",
            type: .synology,
            synologyConnectionMode: .quickConnect,
            connectionConfiguration: SourceConnectionConfiguration(
                remoteAccessMode: .vendor,
                vendorIdentifier: "family-nas"
            ),
            palveniConnect: Self.binding
        )
        let unresolvedDSM = quickConnect.applyingConnectionCandidate(tunnel)
        #expect(unresolvedDSM.host == nil)
        #expect(unresolvedDSM.synologyConnectionMode == .address)

        let elsewhere = SourceConnectionCandidate(
            kind: .palveniConnect,
            endpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false)
        )
        #expect(source.applyingConnectionCandidate(elsewhere).host == nil)
    }

    @Test func applyingAResolvedTunnelMatchesResolvingThePort() {
        let source = navidrome()
        let resolvedCandidate = SourceConnectionCandidate(
            kind: .palveniConnect,
            endpoint: SourceConnectionEndpoint(host: PalveniConnectBinding.loopbackHost, port: 50_123, useSsl: false)
        )
        #expect(source.applyingConnectionCandidate(resolvedCandidate) == source.resolvingPalveniConnect(port: 50_123))
    }

    @Test func routedSourceAsksTheProviderOnlyForTheTunnel() async throws {
        let source = navidrome()
        let unbound = navidrome(binding: nil)
        let tunnel = self.tunnel
        let local = try #require(source.connectionCandidates.first)
        let direct = try await source.routedSource(for: local, palveniConnectPorts: nil)
        #expect(direct == source.applyingConnectionCandidate(local))

        let ports = RecordingPortProvider(port: 50_123)
        let routed = try await source.routedSource(for: tunnel, palveniConnectPorts: ports)
        #expect(routed == source.resolvingPalveniConnect(port: 50_123))
        #expect(await ports.requests == [Self.binding])

        await #expect(throws: PalveniConnectRouteError.portProviderMissing) {
            _ = try await source.routedSource(for: tunnel, palveniConnectPorts: nil)
        }
        await #expect(throws: PalveniConnectRouteError.invalidPort) {
            _ = try await source.routedSource(for: tunnel, palveniConnectPorts: RecordingPortProvider(port: 0))
        }
        await #expect(throws: PalveniConnectRouteError.routeUnavailable) {
            _ = try await unbound.routedSource(for: tunnel, palveniConnectPorts: ports)
        }
        do {
            _ = try await source.routedSource(for: tunnel, palveniConnectPorts: FailingPortProvider())
            Issue.record("The provider's error should reach the router")
        } catch {
            #expect((error as? URLError)?.code == .notConnectedToInternet)
        }
    }

    // MARK: - 指纹与扫描范围

    @Test func sourcesWithoutABindingKeepTheirExactFingerprint() {
        let legacy = MusicSource(
            id: "palveni-golden", name: "NAS", type: .webdav,
            host: "NAS.local", port: 5005, useSsl: false, username: " listener "
        )
        #expect(MusicSourceScopeFingerprint.make(for: legacy)
            == "c4a1e384c972de56176be410fae6f1a3849ed7a69b8e3f6c7ed1560b8168de01")
    }

    @Test func bindingIdentityCountsTowardTheScopeButNotTheCredentialScope() {
        let without = navidrome(binding: nil)
        let bound = navidrome()
        #expect(MusicSourceScopeFingerprint.make(for: bound) != MusicSourceScopeFingerprint.make(for: without))
        #expect(MusicSourceScopeFingerprint.credentialScope(for: bound)
            == MusicSourceScopeFingerprint.credentialScope(for: without))

        var renamed = Self.binding
        renamed.nodeName = "Attic"
        renamed.serviceName = "Music"
        #expect(MusicSourceScopeFingerprint.make(for: navidrome(binding: renamed))
            == MusicSourceScopeFingerprint.make(for: bound))

        var otherNode = Self.binding
        otherNode.nodeID = "node-2"
        #expect(MusicSourceScopeFingerprint.make(for: navidrome(binding: otherNode))
            != MusicSourceScopeFingerprint.make(for: bound))
    }

    @Test func editingTheTunnelDoesNotForceARescan() {
        let without = navidrome(binding: nil)
        var otherNode = Self.binding
        otherNode.nodeID = "node-2"
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: without, current: navidrome()))
        #expect(SourceScanContentScopePolicy.contentUnchanged(previous: navidrome(), current: without))
        #expect(SourceScanContentScopePolicy.contentUnchanged(
            previous: navidrome(), current: navidrome(binding: otherNode)
        ))
    }

    // MARK: - 线路名、握手预算与卡片

    @Test func routeTextAndBudgets() throws {
        #expect(SourceConnectionRouteNamingPolicy.defaultLabel(for: .palveniConnect) == nil)
        #expect(SourceConnectionHandshakePolicy.timeout(
            for: .palveniConnect, availableKinds: [.localAddress, .palveniConnect]
        ) == SourceConnectionHandshakePolicy.vendorFallbackTimeout)

        let source = navidrome()
        let summary = try #require(source.connectionSummary)
        #expect(summary.hasSuffix(PMString("source_connection_palveni_connect") + " Home NAS/Navidrome"))
        #expect(navidrome(binding: nil).connectionSummary?.contains("Home NAS") == false)
        #expect(SourceCardPresentationPolicy.compactAddress(for: source, displayedRoute: tunnel)
            == "Home NAS/Navidrome")
    }

    @Test func tappingThroughRoutesIncludesTheTunnel() throws {
        let routes = navidrome().configuredConnectionCandidates
        let alternative = SourceConnectionCandidateKind.alternative(Self.routeID)
        #expect(SourceConnectionRouteNamingPolicy.nextRoute(after: .publicAddress, in: routes) == alternative)
        #expect(SourceConnectionRouteNamingPolicy.nextRoute(after: alternative, in: routes) == .palveniConnect)
        #expect(SourceConnectionRouteNamingPolicy.nextRoute(after: .palveniConnect, in: routes) == .localAddress)
        let local = try #require(routes.first)
        #expect(SourceConnectionRouteNamingPolicy.nextRoute(after: .localAddress, in: [local, tunnel]) == .palveniConnect)
        #expect(SourceConnectionRouteNamingPolicy.nextRoute(after: .palveniConnect, in: [local, tunnel]) == .localAddress)
    }

    // MARK: - 探测

    @Test func aLoopbackListenerNeverWinsTheRouteRace() async {
        let resolvedTunnel = SourceConnectionCandidate(
            kind: .palveniConnect,
            endpoint: SourceConnectionEndpoint(host: PalveniConnectBinding.loopbackHost, port: 50_123, useSsl: false)
        )
        let wan = SourceConnectionCandidate(
            kind: .publicAddress,
            endpoint: SourceConnectionEndpoint(host: "wan.invalid", port: 443, useSsl: true)
        )
        let probed = ProbedHosts()
        let winner = await SourceConnectionRouteRace.firstReachable(
            in: [resolvedTunnel, wan], prefersLocalNetwork: true
        ) { endpoint in
            await probed.record(endpoint.host)
            if endpoint.host != PalveniConnectBinding.loopbackHost { throw URLError(.cannotConnectToHost) }
        }
        #expect(winner == nil)
        #expect(await probed.hosts == ["wan.invalid"])
    }

    @Test func streamRouterSkipsTheTunnelUntilAPortProviderIsWired() async throws {
        let probed = ProbedHosts()
        let registry = StreamResolverRegistry(runtime: SourceConnectionRuntime(), endpointProbe: { endpoint in
            await probed.record(endpoint.host)
            throw URLError(.cannotConnectToHost)
        })
        let resolver = HostRecordingResolver()
        await registry.register(resolver, for: [.navidrome])
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: "tunnel-only")

        let tunnelOnly = MusicSource(
            id: "tunnel-only",
            name: "Remote only",
            type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(),
            palveniConnect: Self.binding
        )
        await #expect(throws: StreamResolveError.cannotBuildURL) {
            _ = try await registry.streamURL(for: song, source: tunnelOnly, credential: nil)
        }

        do {
            _ = try await registry.streamURL(for: song, source: navidrome(), credential: nil)
            Issue.record("Every direct route is down and the tunnel has no port yet")
        } catch {
            #expect((error as? URLError)?.code == .cannotConnectToHost)
        }
        #expect(await resolver.hosts.isEmpty)
        #expect(await probed.hosts.contains(PalveniConnectBinding.loopbackHost) == false)
    }

    @Test func aTunnelKeepsPlaybackInsideTheConnector() {
        let single = MusicSource(
            id: "single", name: "LAN", type: .navidrome,
            connectionConfiguration: SourceConnectionConfiguration(
                localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false)
            )
        )
        #expect(!single.routesThroughConnector)
        var withTunnel = single
        withTunnel.palveniConnect = Self.binding
        #expect(withTunnel.routesThroughConnector)
        #expect(navidrome().routesThroughConnector)

        var tunnelOnly = single
        tunnelOnly.connectionConfiguration = SourceConnectionConfiguration()
        tunnelOnly.palveniConnect = Self.binding
        #expect(tunnelOnly.connectionCandidates.map(\.kind) == [.palveniConnect])
        #expect(tunnelOnly.routesThroughConnector)

        // 只存了主机地址的老格式源:没有多线路配置,加了绑定后线路是「那个地址 + 隧道」。
        var legacy = MusicSource(
            id: "legacy", name: "Legacy", type: .navidrome, host: "192.168.1.10", port: 4533, useSsl: false
        )
        #expect(legacy.connectionConfiguration == nil)
        #expect(!legacy.routesThroughConnector)
        #expect(!legacy.usesConnectionRoutes)
        legacy.palveniConnect = Self.binding
        #expect(legacy.connectionCandidates.map(\.kind) == [.localAddress, .palveniConnect])
        #expect(legacy.routesThroughConnector)
        #expect(legacy.usesConnectionRoutes)
    }

    @Test func routersUseRoutesForConfigurationsAndUsableBindings() {
        #expect(navidrome(binding: nil).usesConnectionRoutes)
        var legacy = MusicSource(id: "legacy", name: "Legacy SMB", type: .smb, host: "192.168.1.20")
        #expect(!legacy.usesConnectionRoutes)
        // 绑定不完整、建不了线路时不算。
        var unusable = Self.binding
        unusable.serviceID = " "
        legacy.palveniConnect = unusable
        #expect(!legacy.usesConnectionRoutes)
        legacy.palveniConnect = Self.binding
        #expect(legacy.usesConnectionRoutes)
        #expect(legacy.connectionCandidates.map(\.kind) == [.localAddress, .palveniConnect])
    }

    @Test func httpsThroughTheTunnelAlwaysBorrowsTheServiceIdentity() {
        #expect(navidrome().routeUsesAlternateTLSIdentity(tunnel))
        var cleartext = Self.binding
        cleartext.scheme = "http"
        #expect(!navidrome(binding: cleartext).routeUsesAlternateTLSIdentity(tunnel))
        let local = SourceConnectionCandidate(
            kind: .localAddress,
            endpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 4533, useSsl: false, pathPrefix: "/music")
        )
        #expect(!navidrome().routeUsesAlternateTLSIdentity(local))
    }

    @Test func streamRouterFallsBackToTheTunnelOnceAPortProviderIsWired() async throws {
        let registry = StreamResolverRegistry(runtime: SourceConnectionRuntime(), endpointProbe: { _ in
            throw URLError(.cannotConnectToHost)
        })
        let resolver = HostRecordingResolver()
        await registry.register(resolver, for: [.navidrome])
        let ports = RecordingPortProvider(port: 51_234)
        await registry.setPalveniConnectPorts(ports)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: "palveni-navidrome")

        let url = try await registry.streamURL(for: song, source: navidrome(), credential: nil)
        #expect(url.host == PalveniConnectBinding.loopbackHost)
        #expect(await resolver.hosts == [PalveniConnectBinding.loopbackHost])
        #expect(await ports.requests == [Self.binding])
    }

    @Test func aSignedOutTunnelLeavesTheDirectRoutesErrorInPlace() async {
        let registry = StreamResolverRegistry(runtime: SourceConnectionRuntime(), endpointProbe: { _ in
            throw URLError(.cannotConnectToHost)
        })
        let resolver = HostRecordingResolver()
        await registry.register(resolver, for: [.navidrome])
        await registry.setPalveniConnectPorts(SignedOutPortProvider())
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: "palveni-navidrome")

        do {
            _ = try await registry.streamURL(for: song, source: navidrome(), credential: nil)
            Issue.record("Every route is down and the tunnel is signed out")
        } catch {
            #expect((error as? URLError)?.code == .cannotConnectToHost)
        }
        #expect(await resolver.hosts.isEmpty)
    }

    // MARK: - 服务器身份核对

    /// 同一个媒体服务器源:内网线路发凭据前照旧核对服务器身份;隧道副本落在本机回环上,
    /// 按回环豁免,不去读身份(明文和经隧道的 https 都一样)。
    @Test func identityCheckCoversThePrivateRouteButExemptsTheTunnel() async throws {
        var cleartext = Self.binding
        cleartext.scheme = "http"
        for binding in [Self.binding, cleartext] {
            let jellyfin = MusicSource(
                id: "palveni-jellyfin",
                name: "Jellyfin",
                type: .jellyfin,
                connectionConfiguration: SourceConnectionConfiguration(
                    localEndpoint: SourceConnectionEndpoint(host: "192.168.1.10", port: 8096, useSsl: false)
                ),
                palveniConnect: binding
            )
            #expect(jellyfin.connectionCandidates.map(\.kind) == [.localAddress, .palveniConnect])

            let local = try #require(jellyfin.connectionCandidates.first)
            let lanTarget = try #require(
                StreamResolverRegistry.serverIdentityTarget(for: jellyfin.applyingConnectionCandidate(local))
            )
            #expect(lanTarget.scope == .privateNetwork)
            #expect(ServerIdentityPinPolicy.requiresCheck(
                scope: lanTarget.scope, transportAuthenticatesServer: lanTarget.transportAuthenticatesServer
            ))

            let tunnelled = try #require(jellyfin.resolvingPalveniConnect(port: 51_234))
            let tunnelTarget = try #require(StreamResolverRegistry.serverIdentityTarget(for: tunnelled))
            #expect(tunnelTarget.baseURL.host() == PalveniConnectBinding.loopbackHost)
            #expect(tunnelTarget.scope == .loopback)
            #expect(!ServerIdentityPinPolicy.requiresCheck(
                scope: tunnelTarget.scope, transportAuthenticatesServer: tunnelTarget.transportAuthenticatesServer
            ))

            let gate = ServerIdentityGate(
                store: ServerIdentityPinStore(
                    defaults: try #require(UserDefaults(suiteName: "PalveniIdentity.\(UUID().uuidString)")),
                    notificationCenter: NotificationCenter()
                ),
                routeGeneration: { 1 }
            )
            let fetcher = CountingIdentityFetcher()
            #expect(try await gate.verifyBeforeCredentials(tunnelTarget, fetcher: fetcher) == .notRequired)
            #expect(await fetcher.calls == 0)
        }
    }
}

/// 只记被问了几次;豁免的线路一次都不该问。
private actor CountingIdentityFetcher: ServerIdentityFetching {
    private(set) var calls = 0

    func fetchIdentity(for target: ServerIdentityTarget) async throws -> ServerIdentityPinPolicy.Observation {
        calls += 1
        return .identity("someone-else")
    }
}

private struct SignedOutPortProvider: PalveniConnectPortProvider {
    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        throw PalveniConnectRouteError.notSignedIn
    }
}

/// 旧版本的写法:严格解码,只认得当时有的线路。
private struct OlderConfiguration: Decodable {
    enum Kind: String, Decodable {
        case localAddress, publicAddress, vendorRemote
    }

    let selectedRoute: Kind?
}

private struct OlderAddressRow: Decodable {
    let address: String
    let savedRoute: OlderConfiguration.Kind?
}

private actor RecordingPortProvider: PalveniConnectPortProvider {
    private let port: UInt16
    private(set) var requests: [PalveniConnectBinding] = []

    init(port: UInt16) {
        self.port = port
    }

    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        requests.append(binding)
        return port
    }
}

private struct FailingPortProvider: PalveniConnectPortProvider {
    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        throw URLError(.notConnectedToInternet)
    }
}

private actor ProbedHosts {
    private(set) var hosts: [String] = []

    func record(_ host: String) {
        hosts.append(host)
    }
}

private actor HostRecordingResolver: StreamResolver {
    private(set) var hosts: [String] = []

    func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        hosts.append(source.host ?? "")
        guard let url = URL(string: "https://\(source.host ?? "missing.invalid")/stream") else {
            throw URLError(.badURL)
        }
        return url
    }
}
