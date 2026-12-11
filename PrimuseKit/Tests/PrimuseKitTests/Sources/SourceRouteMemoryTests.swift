import Foundation
import Testing
@testable import PrimuseKit

@Suite("Source route memory")
struct SourceRouteMemoryTests {
    let kinds: [SourceConnectionCandidateKind] = [.localAddress, .publicAddress]

    @Test(.timeLimit(.minutes(1)))
    func fasterThirdLANRouteWinsAndIsReusedUntilTheNetworkChanges() async throws {
        let third = SourceConnectionCandidateKind.alternative(UUID())
        let kinds: [SourceConnectionCandidateKind] = [.localAddress, .alternative(UUID()), third]
        let candidates = kinds.enumerated().map { index, kind in
            SourceConnectionCandidate(kind: kind, endpoint: .init(host: "10.0.0.\(index + 1)", port: 443, useSsl: true))
        }
        let slowProbeStarted = AsyncStream<Void>.makeStream()
        let winner = await SourceConnectionRouteRace.firstReachable(in: candidates, prefersLocalNetwork: true) { endpoint in
            if endpoint.host == "10.0.0.3" {
                for await _ in slowProbeStarted.stream {}
            } else {
                slowProbeStarted.continuation.finish()
                // A slow but otherwise healthy TCP connection remains pending until the race cancels it.
                let pending = AsyncStream<Void>.makeStream()
                defer { pending.continuation.finish() }
                for await _ in pending.stream {}
                try Task.checkCancellation()
            }
        }
        let winningKind = try #require(winner?.kind)
        #expect(winningKind == third)

        let runtime = SourceConnectionRuntime()
        await runtime.record(winningKind, for: "nas")
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true) == third)
        await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true) == .localAddress)
    }

    @Test func handshakeCooldownSteersEveryCallerToThePublicRoute() async {
        let runtime = SourceConnectionRuntime()
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true, now: now) == .localAddress)
        let interval = await runtime.recordLocalHandshakeFailure(for: "nas", now: now)
        #expect(interval == 30)
        // Any connector instance asks the same actor: scan, playback, write-back.
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true, now: now) == .publicAddress)
        #expect(await runtime.isLocalRouteBackedOff(for: "nas", now: now.addingTimeInterval(29)))
        #expect(await !runtime.isLocalRouteBackedOff(for: "nas", now: now.addingTimeInterval(31)))
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true,
                                            now: now.addingTimeInterval(31)) == .localAddress)
        // Other sources are unaffected.
        #expect(await runtime.preferredKind(for: "other", availableKinds: kinds, prefersLocalNetwork: true, now: now) == .localAddress)
    }

    @Test func cooldownOverridesAnActiveLANRecord() async {
        let runtime = SourceConnectionRuntime()
        await runtime.record(.localAddress, for: "nas")
        await runtime.recordLocalHandshakeFailure(for: "nas")
        #expect(await runtime.activeKind(for: "nas") == nil)
        // Vendor relays count as the alternative too.
        #expect(await runtime.preferredKind(for: "nas", availableKinds: [.localAddress, .vendorRemote],
                                            prefersLocalNetwork: true) == .vendorRemote)
        // A LAN-only source always keeps its one route.
        #expect(await runtime.preferredKind(for: "nas", availableKinds: [.localAddress],
                                            prefersLocalNetwork: true) == .localAddress)
    }

    @Test func cooldownGrowsWithConsecutiveFailuresAndResetsOnSuccess() async {
        let runtime = SourceConnectionRuntime()
        let now = Date(timeIntervalSince1970: 5_000)
        var intervals: [TimeInterval] = []
        for _ in 0..<6 { intervals.append(await runtime.recordLocalHandshakeFailure(for: "nas", now: now)) }
        #expect(intervals == [30, 60, 120, 300, 300, 300])
        #expect(await runtime.localHandshakeFailureCount(for: "nas") == 6)
        await runtime.record(.localAddress, for: "nas")
        #expect(await runtime.localHandshakeFailureCount(for: "nas") == 0)
        #expect(await !runtime.isLocalRouteBackedOff(for: "nas", now: now))
        #expect(await runtime.recordLocalHandshakeFailure(for: "nas", now: now) == 30)
        // Recording the public route does not reset the LAN's history.
        await runtime.record(.publicAddress, for: "nas")
        #expect(await runtime.recordLocalHandshakeFailure(for: "nas", now: now) == 60)
    }

    @Test func onlyARealPathChangeClearsTheCooldown() async {
        let runtime = SourceConnectionRuntime()
        await runtime.recordLocalHandshakeFailure(for: "nas")
        let generation = await runtime.routeGeneration()
        await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: false)
        #expect(await runtime.isLocalRouteBackedOff(for: "nas"))
        #expect(await runtime.routeGeneration() == generation)
        await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        #expect(await !runtime.isLocalRouteBackedOff(for: "nas"))
        #expect(await runtime.localHandshakeFailureCount(for: "nas") == 0)
        #expect(await runtime.routeGeneration() == generation &+ 1)
        await runtime.recordLocalHandshakeFailure(for: "nas")
        await runtime.invalidate(sourceID: "nas")
        #expect(await !runtime.isLocalRouteBackedOff(for: "nas"))
    }

    @Test func fingerprintAdvancesOnlyOnMaterialChange() {
        func path(
            _ interfaces: [String] = ["wifi:en0"], gateways: [String] = ["192.168.1.1:0"],
            status: String = "satisfied", expensive: Bool = false
        ) -> SourceNetworkPathFingerprint {
            SourceNetworkPathFingerprint(status: status, interfaces: interfaces, gateways: gateways,
                                         supportsIPv4: true, supportsIPv6: true,
                                         isExpensive: expensive, isConstrained: false)
        }
        let home = path()
        #expect(SourceNetworkPathFingerprint.transition(from: nil, to: home) == .initial)
        #expect(SourceNetworkPathFingerprint.transition(from: home, to: path()) == .unchanged)
        // Order of the interface list is not a change.
        #expect(SourceNetworkPathFingerprint.transition(
            from: path(["wifi:en0", "other:utun3"]), to: path(["other:utun3", "wifi:en0"])) == .unchanged)
        #expect(SourceNetworkPathFingerprint.transition(from: home, to: path(gateways: ["10.0.0.1:0"])) == .changed)
        #expect(SourceNetworkPathFingerprint.transition(from: home, to: path(["wifi:en0", "other:utun3"])) == .changed)
        #expect(SourceNetworkPathFingerprint.transition(from: home, to: path(["cellular:pdp_ip0"], expensive: true)) == .changed)
        #expect(SourceNetworkPathFingerprint.transition(from: home, to: path(status: "unsatisfied")) == .changed)
        let summary = path(["wifi:en0", "other:utun3"]).diagnosticSummary(
            condition: SourceRoutePathCondition(interfaceClass: .directLocal, usesTunnel: true))
        #expect(summary.contains("tunnel=true"))
        #expect(summary.contains("interfaces=other,wifi"))
        #expect(!summary.contains("192.168"))
    }

    @Test func returningToWiFiWithTheSameAvailableInterfacesRetriesTheLAN() async {
        let runtime = SourceConnectionRuntime()
        let cellular = SourceNetworkPathFingerprint(
            status: "satisfied", interfaces: ["wifi:en0", "cellular:pdp_ip0"], gateways: [],
            supportsIPv4: true, supportsIPv6: true, isExpensive: false, isConstrained: false,
            usedInterfaceTypes: [.cellular]
        )
        await runtime.recordDiagnosis(.init(workingKind: .publicAddress, localFailed: true), for: "nas")
        var wifi = cellular
        wifi.usedInterfaceTypes = [.wifi]
        let transition = SourceNetworkPathFingerprint.transition(from: cellular, to: wifi)
        await runtime.observeNetworkPath(condition: .init(interfaceClass: .directLocal), pathChanged: transition == .changed)
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds) == .localAddress)
    }

    @Test func dnsAndAddressFamilyChangesInvalidateThePublicRouteVerdict() {
        let dualStack = SourceNetworkPathFingerprint(
            status: "satisfied", interfaces: ["wifi:en0"], gateways: [],
            supportsIPv4: true, supportsIPv6: true, isExpensive: false, isConstrained: false,
            usedInterfaceTypes: [.wifi]
        )
        for flag in [\SourceNetworkPathFingerprint.supportsDNS, \.supportsIPv4, \.supportsIPv6] {
            var previous = dualStack
            previous[keyPath: flag] = false
            #expect(SourceNetworkPathFingerprint.transition(from: previous, to: dualStack) == .changed)
        }
    }

    @Test func backedOffPrivateEndpointDoesNotSpeakForReachability() async {
        let lan = SourceConnectionEndpoint(host: "192.168.0.50", port: 5001, useSsl: true)
        let wan = SourceConnectionEndpoint(host: "nas.example.com", port: 5001, useSsl: true)
        let candidates = [
            SourceConnectionCandidate(kind: .localAddress, endpoint: lan),
            SourceConnectionCandidate(kind: .publicAddress, endpoint: wan),
        ]
        // A TUN proxy answers the private address; the public one is down.
        let probe: SourceNetworkFailurePolicy.EndpointProbe = { endpoint in
            if endpoint.host == "nas.example.com" { throw URLError(.cannotConnectToHost) }
        }
        let trusted = await SourceNetworkFailurePolicy.allEndpointsAreUnreachable(
            SourceNetworkFailurePolicy.availabilityEndpoints(candidates, localRouteBackedOff: false), probe: probe)
        #expect(trusted == false)
        let backedOff = await SourceNetworkFailurePolicy.allEndpointsAreUnreachable(
            SourceNetworkFailurePolicy.availabilityEndpoints(candidates, localRouteBackedOff: true), probe: probe)
        #expect(backedOff == true)
        // With a vendor relay left, the source is never declared down.
        let relay = [candidates[0], SourceConnectionCandidate(kind: .vendorRemote)]
        #expect(await SourceNetworkFailurePolicy.allEndpointsAreUnreachable(
            SourceNetworkFailurePolicy.availabilityEndpoints(relay, localRouteBackedOff: true), probe: probe) == false)
        // A LAN-only source keeps its only endpoint.
        #expect(SourceNetworkFailurePolicy.availabilityEndpoints([candidates[0]], localRouteBackedOff: true) == [lan])
    }

    @Test func stalledHandshakeClassification() {
        #expect(SourceNetworkFailurePolicy.isStalledHandshake(URLError(.timedOut)))
        #expect(SourceNetworkFailurePolicy.isStalledHandshake(URLError(.networkConnectionLost)))
        #expect(SourceNetworkFailurePolicy.isStalledHandshake(URLError(.secureConnectionFailed)))
        #expect(SourceNetworkFailurePolicy.isStalledHandshake(NSError(domain: "wrapper", code: 1, userInfo: [
            NSUnderlyingErrorKey: URLError(.secureConnectionFailed)])))
        #expect(!SourceNetworkFailurePolicy.isStalledHandshake(URLError(.serverCertificateUntrusted)))
        #expect(!SourceNetworkFailurePolicy.isStalledHandshake(URLError(.userAuthenticationRequired)))
        #expect(!SourceNetworkFailurePolicy.isStalledHandshake(CancellationError()))
        #expect(!SourceNetworkFailurePolicy.isStalledHandshake(URLError(.cancelled)))
    }

    @Test func signedInConnectorsProveTheirRouteAgainAfterAPathChange() async {
        let runtime = SourceConnectionRuntime()
        let signedInOn = await runtime.routeGeneration()
        #expect(!SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: signedInOn, currentGeneration: await runtime.routeGeneration()))
        // Repeated callbacks for the same path do not cost a request.
        await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: false)
        #expect(!SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: signedInOn, currentGeneration: await runtime.routeGeneration()))
        await runtime.observeNetworkPath(prefersLocalNetwork: false, pathChanged: true)
        #expect(SourceSessionRouteValidation.needsRevalidation(
            verifiedGeneration: signedInOn, currentGeneration: await runtime.routeGeneration()))
        #expect(SourceSessionRouteValidation.needsRevalidation(verifiedGeneration: nil, currentGeneration: 0))
    }

    @Test func routableAddressClassificationFiltersCompanionLinksWhilePreservingSplitTunnels() {
        #expect(!SourceInterfaceAddressSummary.isRoutableIPv4(0x0000_0000)) // 0.0.0.0
        #expect(!SourceInterfaceAddressSummary.isRoutableIPv4(0x7F00_0001)) // 127.0.0.1
        #expect(!SourceInterfaceAddressSummary.isRoutableIPv4(0xA9FE_0102)) // 169.254.1.2
        #expect(!SourceInterfaceAddressSummary.isRoutableIPv4(0xE000_0001)) // 224.0.0.1
        #expect(SourceInterfaceAddressSummary.isRoutableIPv4(0x6440_0007))  // 100.64.0.7 Tailscale
        #expect(SourceInterfaceAddressSummary.isRoutableIPv4(0xC612_0001))  // 198.18.0.1 TUN
        #expect(SourceInterfaceAddressSummary.isRoutableIPv4(0xC0A8_010A))  // 192.168.1.10 LAN

        let linkLocalV6: [UInt8] = [0xFE, 0x80] + Array(repeating: 0, count: 13) + [1]
        let ulaV6: [UInt8] = [0xFD, 0x7A] + Array(repeating: 0, count: 13) + [2]
        let globalV6: [UInt8] = [0x24, 0x0E] + Array(repeating: 0, count: 13) + [3]
        #expect(SourceInterfaceAddressSummary.classifyIPv6(linkLocalV6) == .nonRoutable)
        #expect(SourceInterfaceAddressSummary.classifyIPv6(ulaV6) == .uniqueLocal)
        #expect(SourceInterfaceAddressSummary.classifyIPv6(globalV6) == .globalUnicast)

        let addresses: [String: SourceInterfaceAddressSummary] = [
            "en0": .init(hasRoutableIPv4: true, hasGlobalIPv6: true),
            "pdp_ip0": .init(hasGlobalIPv6: true), // IPv6-only NAT64 carrier
            "awdl0": .init(), // link-local only
            "anpi0": .init(), // no L3 IP
            "anri0": .init(), // unenumerated Apple companion interface
            "utun0": .init(isPointToPoint: true), // IDS fe80:: control channel
            "utun10": .init(isPointToPoint: true, mtu: 16_000, hasUniqueLocalIPv6: true), // CoreDevice debug tunnel
            "utun4": .init(isPointToPoint: true, mtu: 1280, hasRoutableIPv4: true, hasUniqueLocalIPv6: true), // Split-tunnel Tailscale
            "utun5": .init(isPointToPoint: true, mtu: 1420, hasUniqueLocalIPv6: true), // IPv6-only WireGuard ULA
            "awdl_custom0": .init(hasRoutableIPv4: true), // Hypothetical 3rd-party NIC with arbitrary name
        ]

        let baseline = SourceNetworkPathFingerprint.routableInterfaces(
            [("cellular", "pdp_ip0"), ("wifi", "en0"), ("wifi", "awdl0")],
            interfaceAddresses: addresses
        )
        let companionFlap = SourceNetworkPathFingerprint.routableInterfaces(
            [
                ("cellular", "pdp_ip0"), ("other", "utun0"), ("other", "utun10"),
                ("other", "anpi0"), ("other", "anri0"), ("wifi", "en0"), ("wifi", "awdl0"),
            ],
            interfaceAddresses: addresses
        )
        #expect(baseline == ["cellular:pdp_ip0", "wifi:en0"])
        #expect(companionFlap == baseline)

        // Split-tunnel and custom-named extensions are retained even when default route stays on Wi-Fi.
        let withSplitTunnels = SourceNetworkPathFingerprint.routableInterfaces(
            [
                ("cellular", "pdp_ip0"), ("other", "utun0"), ("other", "utun4"),
                ("other", "utun5"), ("other", "awdl_custom0"), ("wifi", "en0"),
            ],
            interfaceAddresses: addresses
        )
        #expect(withSplitTunnels == [
            "cellular:pdp_ip0", "other:utun4", "other:utun5", "other:awdl_custom0", "wifi:en0",
        ])
        #expect(!SourceInterfaceAddressSummary.currentInterfaces().isEmpty)
    }

    @Test func stabilizerPublishesLeadingChangeWithZeroDelayAndCoalescesFollowUpBursts() {
        func path(_ interfaces: [String], status: String = "satisfied") -> SourceNetworkPathFingerprint {
            SourceNetworkPathFingerprint(
                status: status, interfaces: interfaces, gateways: ["192.168.1.1"],
                supportsIPv4: true, supportsIPv6: true, isExpensive: false, isConstrained: false,
                usedInterfaceTypes: [.wifi]
            )
        }

        var stabilizer = SourceNetworkPathStabilizer()
        let wifi = path(["wifi:en0"])
        let tunnelV4 = path(["wifi:en0", "other:utun4"])
        let tunnelDualStack = path(["wifi:en0", "other:utun4", "other:utun5"])
        let offline = path([], status: "unsatisfied")

        // Initial path publishes immediately without arming a cooldown, so a VPN/Wi-Fi
        // switch right after launch also takes effect with 0ms latency.
        #expect(stabilizer.observe(wifi) == .publishImmediately(.initial, cooldownToken: nil, cooldownSeconds: 0))
        #expect(stabilizer.observe(wifi) == .none)

        // First real switch (Wi-Fi change / split-tunnel toggle) publishes in 0ms.
        guard case .publishImmediately(.changed, let token1?, let seconds1) = stabilizer.observe(tunnelV4) else {
            Issue.record("Expected 0ms leading-edge publish for idle route change")
            return
        }
        #expect(seconds1 == 1)

        // Round-trip oscillation inside cooldown (tunnelV4 -> wifi -> tunnelV4) emits nothing.
        #expect(stabilizer.observe(wifi) == .none)
        #expect(stabilizer.observe(tunnelV4) == .none)
        #expect(stabilizer.finishCooldown(token: token1) == .settled)
        #expect(stabilizer.activeCooldownToken == nil)

        // Idle again: next real switch is 0ms instant again; follow-up bursts inside
        // cooldown coalesce and escalate cooldown duration (1s -> 2s -> 4s), then reset.
        guard case .publishImmediately(.changed, let token2?, let seconds2) = stabilizer.observe(wifi) else {
            Issue.record("Expected 0ms leading-edge publish after quiet window")
            return
        }
        #expect(seconds2 == 1)
        #expect(stabilizer.observe(tunnelV4) == .none)
        #expect(stabilizer.observe(tunnelDualStack) == .none)
        guard case .publishTrailing(let trailing1, let token3, let seconds3) = stabilizer.finishCooldown(token: token2) else {
            Issue.record("Expected single trailing settle for tunnelDualStack")
            return
        }
        #expect(trailing1 == tunnelDualStack)
        #expect(seconds3 == 2)

        #expect(stabilizer.observe(wifi) == .none)
        guard case .publishTrailing(let trailing2, let token4, let seconds4) = stabilizer.finishCooldown(token: token3) else {
            Issue.record("Expected escalated trailing settle for sustained oscillation")
            return
        }
        #expect(trailing2 == wifi)
        #expect(seconds4 == 4)

        // Offline/online status transitions always publish immediately even mid-cooldown.
        guard case .publishImmediately(.changed, let offlineToken?, let offlineSeconds) = stabilizer.observe(offline) else {
            Issue.record("Expected immediate offline publish during active cooldown")
            return
        }
        #expect(offlineSeconds == 1)
        #expect(stabilizer.finishCooldown(token: token4) == .settled)
        #expect(stabilizer.finishCooldown(token: offlineToken) == .settled)
        #expect(stabilizer.activeCooldownToken == nil)
    }

    @Test func failedLocalProbeMarksLocalRouteRejectedAndExcludesItFromAdditionalRouteRaces() async {
        let runtime = SourceConnectionRuntime()
        let now = Date(timeIntervalSince1970: 2_000)
        await runtime.recordFailure(of: .localAddress, for: "nas", reason: .timedOut, now: now)
        #expect(await runtime.isLocalRouteRejected(for: "nas", now: now.addingTimeInterval(1)))

        let ddnsID = UUID()
        let candidates = [
            SourceConnectionCandidate(
                kind: .localAddress,
                endpoint: SourceConnectionEndpoint(host: "192.168.1.20", port: 8000, useSsl: false)
            ),
            SourceConnectionCandidate(
                kind: .alternative(ddnsID),
                endpoint: SourceConnectionEndpoint(host: "nas.example.com", port: 8443, useSsl: true)
            )
        ]
        // Even if a local device or VPN later answers 192.168.1.20 inside the cooldown,
        // probeAdditionalRoutes skips the rejected LAN candidate and picks the remote route.
        let winner = await runtime.probeAdditionalRoutes(candidates, for: "nas", now: now.addingTimeInterval(1)) { _ in }
        #expect(winner == .alternative(ddnsID))

        await runtime.invalidate(sourceID: "nas")
        #expect(await !runtime.isLocalRouteRejected(for: "nas", now: now.addingTimeInterval(1)))
    }

    @Test func fingerprintObservationDeduplicatesMonitorsAndDetectsSameGatewaySSIDSwitch() async {
        let runtime = SourceConnectionRuntime()
        let homeCondition = SourceRoutePathCondition(interfaceClass: .directLocal)
        let homeFingerprint = SourceNetworkPathFingerprint(
            status: "satisfied",
            interfaces: ["wifi:en0"],
            gateways: ["192.168.1.1"],
            supportsIPv4: true,
            supportsIPv6: true,
            isExpensive: false,
            isConstrained: false,
            usedInterfaceTypes: [.wifi],
            localIPv4Addresses: [0xC0A8_0132]
        )
        let initialGeneration = await runtime.routeGeneration()
        await runtime.observeNetworkPath(fingerprint: homeFingerprint, condition: homeCondition)
        // First ever fingerprint establishes baseline without incrementing generation.
        #expect(await runtime.routeGeneration() == initialGeneration)

        // Second monitor reporting the exact same fingerprint does not reset active routes.
        await runtime.record(.localAddress, for: "nas")
        await runtime.observeNetworkPath(fingerprint: homeFingerprint, condition: homeCondition)
        #expect(await runtime.routeGeneration() == initialGeneration)
        #expect(await runtime.activeKind(for: "nas") == .localAddress)

        // Switching to another Wi-Fi that also uses 192.168.1.1 as gateway but assigns a different IPv4
        // address advances routeGeneration once and clears the stale active LAN route.
        let officeFingerprint = SourceNetworkPathFingerprint(
            status: "satisfied",
            interfaces: ["wifi:en0"],
            gateways: ["192.168.1.1"],
            supportsIPv4: true,
            supportsIPv6: true,
            isExpensive: false,
            isConstrained: false,
            usedInterfaceTypes: [.wifi],
            localIPv4Addresses: [0xC0A8_0180]
        )
        await runtime.observeNetworkPath(fingerprint: officeFingerprint, condition: homeCondition)
        #expect(await runtime.routeGeneration() == initialGeneration &+ 1)
        #expect(await runtime.activeKind(for: "nas") == nil)
    }

    @Test func failedPublicRoutesCoolDownAndPromotePalveniConnect() async {
        let alt1 = SourceConnectionCandidateKind.alternative(UUID())
        let alt2 = SourceConnectionCandidateKind.alternative(UUID())
        let kinds: [SourceConnectionCandidateKind] = [.localAddress, .publicAddress, alt1, alt2, .palveniConnect]
        let runtime = SourceConnectionRuntime()
        let now = Date(timeIntervalSince1970: 3_000)

        await runtime.recordFailure(of: .localAddress, for: "nas", reason: .refused, now: now)
        await runtime.recordFailure(of: .publicAddress, for: "nas", reason: .timedOut, now: now)
        await runtime.recordFailure(of: alt1, for: "nas", reason: .refused, now: now)
        #expect(await runtime.isDirectRouteRejected(.publicAddress, for: "nas", now: now.addingTimeInterval(5)))
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true, now: now.addingTimeInterval(5)) == alt2)

        await runtime.recordFailure(of: alt2, for: "nas", reason: .refused, now: now)
        #expect(await runtime.preferredKind(for: "nas", availableKinds: kinds, prefersLocalNetwork: true, now: now.addingTimeInterval(5)) == .palveniConnect)
    }

    @Test func standbyCellularRadioFlapOnIPv4OnlyWiFiKeepsStableRouteSignatureWhileSameGatewaySSIDSwitchAdvancesIt() {
        let en0WiFiA = SourceInterfaceAddressSummary(
            hasRoutableIPv4: true,
            hasGlobalIPv6: false,
            routableIPv4Addresses: [0xC0A8_0058] // 192.168.0.88
        )
        let pdpSleeping = SourceInterfaceAddressSummary(
            hasRoutableIPv4: true,
            hasGlobalIPv6: false,
            routableIPv4Addresses: [0x0A12_3456]
        )
        let pdpAwakeIPv6 = SourceInterfaceAddressSummary(
            hasRoutableIPv4: true,
            hasGlobalIPv6: true,
            routableIPv4Addresses: [0x0A99_8877]
        )

        let projectionIdle = SourceNetworkPathFingerprint.activeRouteProjection(
            availableInterfaces: [(.cellular, "pdp_ip0"), (.wifi, "en0")],
            usedInterfaceTypes: [.wifi],
            gateways: ["192.168.0.1:0"],
            supportsIPv6: false,
            interfaceAddresses: ["en0": en0WiFiA, "pdp_ip0": pdpSleeping]
        )
        let projectionCellularFlap = SourceNetworkPathFingerprint.activeRouteProjection(
            availableInterfaces: [(.cellular, "pdp_ip0"), (.wifi, "en0")],
            usedInterfaceTypes: [.wifi],
            gateways: ["192.168.0.1:0", "fe80::1%pdp_ip0", "[240e:3a0::1]:0"],
            supportsIPv6: true,
            interfaceAddresses: ["en0": en0WiFiA, "pdp_ip0": pdpAwakeIPv6]
        )

        let fpIdle = SourceNetworkPathFingerprint(
            status: "satisfied",
            interfaces: projectionIdle.interfaces.map { "\($0.type):\($0.name)" },
            gateways: projectionIdle.gateways,
            supportsIPv4: true,
            supportsIPv6: projectionIdle.supportsIPv6,
            isExpensive: false,
            isConstrained: false,
            usedInterfaceTypes: [.wifi],
            localIPv4Addresses: projectionIdle.localIPv4Addresses
        )
        let fpCellularFlap = SourceNetworkPathFingerprint(
            status: "satisfied",
            interfaces: projectionCellularFlap.interfaces.map { "\($0.type):\($0.name)" },
            gateways: projectionCellularFlap.gateways,
            supportsIPv4: true,
            supportsIPv6: projectionCellularFlap.supportsIPv6,
            isExpensive: true,
            isConstrained: false,
            usedInterfaceTypes: [.wifi],
            localIPv4Addresses: projectionCellularFlap.localIPv4Addresses
        )
        #expect(projectionIdle.supportsIPv6 == false)
        #expect(projectionCellularFlap.supportsIPv6 == false)
        #expect(projectionCellularFlap.gateways == ["192.168.0.1:0"])
        #expect(fpIdle.routeSignature == fpCellularFlap.routeSignature)

        // Moving to another Wi-Fi that shares gateway 192.168.0.1 but assigns 192.168.0.105 MUST change signature.
        let en0WiFiB = SourceInterfaceAddressSummary(
            hasRoutableIPv4: true,
            hasGlobalIPv6: false,
            routableIPv4Addresses: [0xC0A8_0069] // 192.168.0.105
        )
        let projectionOtherWiFi = SourceNetworkPathFingerprint.activeRouteProjection(
            availableInterfaces: [(.cellular, "pdp_ip0"), (.wifi, "en0")],
            usedInterfaceTypes: [.wifi],
            gateways: ["192.168.0.1:0"],
            supportsIPv6: false,
            interfaceAddresses: ["en0": en0WiFiB, "pdp_ip0": pdpSleeping]
        )
        let fpOtherWiFi = SourceNetworkPathFingerprint(
            status: "satisfied",
            interfaces: projectionOtherWiFi.interfaces.map { "\($0.type):\($0.name)" },
            gateways: projectionOtherWiFi.gateways,
            supportsIPv4: true,
            supportsIPv6: projectionOtherWiFi.supportsIPv6,
            isExpensive: false,
            isConstrained: false,
            usedInterfaceTypes: [.wifi],
            localIPv4Addresses: projectionOtherWiFi.localIPv4Addresses
        )
        #expect(fpIdle.routeSignature != fpOtherWiFi.routeSignature)
        #expect(SourceNetworkPathFingerprint.transition(from: fpIdle, to: fpOtherWiFi) == .changed)
    }
}
