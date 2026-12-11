import Foundation
import Testing
@testable import PrimuseKit

@Suite struct StreamResolverRoutingTests {
    @Test func aFailedFixedRouteStaysFixedAcrossNetworkChangesUntilAutomaticIsSelected() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            await probe.record(endpoint.host)
            if endpoint.host == "third.invalid" { throw URLError(.cannotConnectToHost) }
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        var source = makeSource(type: .navidrome)
        let routeID = UUID()
        source.connectionConfiguration?.additionalEndpoints = [
            .init(id: routeID, endpoint: .init(host: "third.invalid", port: 443, useSsl: true)),
        ]
        source.connectionConfiguration?.selectedRoute = .localAddress
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let prepared = try await registry.resolveForPreparation(for: song, source: source, credential: nil)
        #expect(prepared.stream.url.host == "lan.invalid")

        source.connectionConfiguration?.selectedRoute = .alternative(routeID)
        for prefersLocal in [nil, false, true] as [Bool?] {
            if let prefersLocal {
                await runtime.observeNetworkPath(prefersLocalNetwork: prefersLocal, pathChanged: true)
            }
            do {
                _ = try await registry.streamURL(for: song, source: source, credential: nil)
                Issue.record("The unreachable fixed route should report its error")
            } catch { #expect((error as? URLError)?.code == .cannotConnectToHost) }
        }
        #expect(await probe.hosts == ["lan.invalid", "third.invalid", "third.invalid", "third.invalid"])
        #expect(await resolver.hosts == ["lan.invalid"])
        #expect(await registry.sessionEpoch(for: source.id) != prepared.sessionEpoch)

        source.connectionConfiguration?.selectedRoute = nil
        let resumed = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(resumed.host == "lan.invalid" || resumed.host == "wan.invalid")
    }

    @Test func missingFixedRouteDoesNotProbeOrLogInToAnyOtherAddress() async throws {
        let probe = RoutingProbe()
        let registry = StreamResolverRegistry(runtime: SourceConnectionRuntime(), endpointProbe: { endpoint in
            await probe.record(endpoint.host)
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        var source = makeSource(type: .navidrome)
        source.connectionConfiguration?.selectedRoute = .alternative(UUID())
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        #expect(source.connectionCandidates.isEmpty)
        #expect(source.diagnosticConnectionCandidates.isEmpty)
        await #expect(throws: StreamResolveError.cannotBuildURL) {
            _ = try await registry.streamURL(for: song, source: source, credential: nil)
        }
        #expect(await probe.hosts.isEmpty)
        #expect(await resolver.hosts.isEmpty)
    }

    @Test func automaticPlaybackCanReachTheThirdEndpointWhenTheFirstTwoAreDown() async throws {
        let runtime = SourceConnectionRuntime()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            if endpoint.host != "third.invalid" { throw URLError(.cannotConnectToHost) }
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        var source = makeSource(type: .navidrome)
        let routeID = UUID()
        source.connectionConfiguration?.additionalEndpoints = [
            .init(id: routeID, endpoint: .init(host: "third.invalid", port: 443, useSsl: true)),
        ]
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "third.invalid")
        #expect(await resolver.hosts == ["third.invalid"])
        #expect(await runtime.activeKind(for: source.id) == .alternative(routeID))
    }

    @Test func serviceAndCancellationErrorsDoNotRetireLAN() async throws {
        let errors: [any Error] = [CancellationError(), URLError(.cancelled),
                                  StreamResolveError.authFailed, StreamResolveError.needs2FA,
                                  StreamResolveError.missingCredential,
                                  StreamResolveError.badServerResponse(503), URLError(.serverCertificateUntrusted)]
        for error in errors {
            let runtime = SourceConnectionRuntime()
            let registry = StreamResolverRegistry(runtime: runtime)
            let resolver = RoutingResolver()
            await registry.register(resolver, for: [.smb])
            let source = makeSource()
            let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
            _ = try await registry.streamURL(for: song, source: source, credential: nil)
            await resolver.failNext(error)
            do {
                _ = try await registry.streamURL(for: song, source: source, credential: nil)
                Issue.record("Expected original error")
            } catch {}
            let result = try await registry.streamURL(for: song, source: source, credential: nil)
            #expect(result.host == "lan.invalid")
            #expect(await runtime.activeKind(for: source.id) == .localAddress)
            #expect(await resolver.hosts == ["lan.invalid", "lan.invalid", "lan.invalid"])
        }
    }

    @Test func networkFailureUsesFallbackAndKeepsItsRoute() async throws {
        let runtime = SourceConnectionRuntime()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            if endpoint.host == "lan.invalid" { throw URLError(.cannotConnectToHost) }
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.smb])
        let source = makeSource()
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        await resolver.failNext(URLError(.networkConnectionLost))
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "wan.invalid")
        #expect(await runtime.activeKind(for: source.id) == .publicAddress)
        #expect(await resolver.hosts == ["lan.invalid", "wan.invalid"])
    }

    @Test func mediaTimeoutDoesNotRetireReachableEndpoint() async throws {
        let runtime = SourceConnectionRuntime()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { _ in })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.smb])
        let source = makeSource()
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        await resolver.failNext(URLError(.timedOut))
        do {
            _ = try await registry.streamURL(for: song, source: source, credential: nil)
            Issue.record("Expected media timeout")
        } catch { #expect((error as? URLError)?.code == .timedOut) }
        #expect(await runtime.activeKind(for: source.id) == .localAddress)
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "lan.invalid")
        #expect(await resolver.hosts == ["lan.invalid", "lan.invalid", "lan.invalid"])
    }

    @Test func failedPreflightIsNotImmediatelyProbedAgain() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            await probe.record(endpoint.host)
            if endpoint.host == "lan.invalid" { throw URLError(.timedOut) }
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "wan.invalid")
        #expect(await probe.hosts == ["lan.invalid", "wan.invalid"])
        #expect(await resolver.hosts == ["wan.invalid"])
    }

    @Test(arguments: [MusicSourceType.navidrome, .smb], [URLError.Code.timedOut, .cannotConnectToHost])
    func networkFailureCooldownMatchesReason(sourceType: MusicSourceType, errorCode: URLError.Code) async throws {
        let runtime = SourceConnectionRuntime()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            if endpoint.host == "lan.invalid" { throw URLError(errorCode) }
        })
        let resolver = RoutingResolver()
        if sourceType == .smb {
            await resolver.failNext(URLError(errorCode))
        }
        await registry.register(resolver, for: [sourceType])
        let source = makeSource(type: sourceType)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let startedAt = Date()
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        let finishedAt = Date()
        #expect(result.host == "wan.invalid")
        #expect(await runtime.activeKind(for: source.id) == .publicAddress)

        let retryInterval: TimeInterval = errorCode == .timedOut ? 8 : 30
        #expect(await runtime.preferredKind(
            for: source.id,
            availableKinds: [.localAddress, .publicAddress],
            prefersLocalNetwork: true,
            now: startedAt.addingTimeInterval(retryInterval - 1)
        ) == .publicAddress)
        #expect(await runtime.preferredKind(
            for: source.id,
            availableKinds: [.localAddress, .publicAddress],
            prefersLocalNetwork: true,
            now: finishedAt.addingTimeInterval(retryInterval + 1)
        ) == .localAddress)
    }

    @Test func serviceNetworkFailureStillRequiresAnIndependentProbe() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            let attempt = await probe.record(endpoint.host)
            if endpoint.host == "lan.invalid", attempt > 1 { throw URLError(.cannotConnectToHost) }
        })
        let resolver = RoutingResolver()
        await resolver.failNext(URLError(.networkConnectionLost))
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "wan.invalid")
        #expect(await probe.hosts == ["lan.invalid", "lan.invalid", "wan.invalid"])
        #expect(await resolver.hosts == ["lan.invalid", "wan.invalid"])
    }

    @Test func preflightCancellationAndTrustErrorsDoNotTryFallback() async throws {
        for expected: any Error in [CancellationError(), URLError(.cancelled), URLError(.serverCertificateUntrusted)] {
            let runtime = SourceConnectionRuntime()
            let probe = RoutingProbe()
            let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
                await probe.record(endpoint.host)
                throw expected
            })
            let resolver = RoutingResolver()
            await registry.register(resolver, for: [.navidrome])
            let source = makeSource(type: .navidrome)
            let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
            do {
                _ = try await registry.streamURL(for: song, source: source, credential: nil)
                Issue.record("Expected original probe failure")
            } catch {
                #expect((error as NSError).domain == (expected as NSError).domain)
                #expect((error as NSError).code == (expected as NSError).code)
            }
            #expect(await probe.hosts == ["lan.invalid"])
            #expect(await resolver.hosts.isEmpty)
        }
    }

    @Test func changedNetworkDoesNotReuseOldPreflightFailure() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            let attempt = await probe.record(endpoint.host)
            if attempt == 1 {
                await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
                throw URLError(.timedOut)
            }
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        do {
            _ = try await registry.streamURL(for: song, source: source, credential: nil)
            Issue.record("Expected original error while the current endpoint is reachable")
        } catch { #expect((error as? URLError)?.code == .timedOut) }
        #expect(await probe.hosts == ["lan.invalid", "lan.invalid"])
        #expect(await resolver.hosts.isEmpty)
        #expect(await runtime.preferredKind(
            for: source.id, availableKinds: [.localAddress, .publicAddress], prefersLocalNetwork: true
        ) == .localAddress)
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "lan.invalid")
    }

    @Test func recentTransferStandsInForThePreflight() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let clock = RoutingClock()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            await probe.record(endpoint.host)
        }, uptime: { clock.now })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        // A check that just passed vouches for the route as briefly as on iPhone.
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts == ["lan.invalid"])
        clock.advance(by: PlaybackSourceAvailabilityPolicy.reachableVerdictLifetime + 1)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts.count == 2)

        await registry.recordTransfer(sourceID: source.id)
        clock.advance(by: PlaybackSourceAvailabilityPolicy.transferEvidenceLifetime - 1)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts.count == 2)
        clock.advance(by: 2)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts == ["lan.invalid", "lan.invalid", "lan.invalid"])
        #expect(await resolver.hosts.count == 5)
    }

    @Test func reconnectAndNetworkChangeDiscardTransferEvidence() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let clock = RoutingClock()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            await probe.record(endpoint.host)
        }, uptime: { clock.now })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        // Nothing has been resolved on a route yet, so there is nothing to vouch for.
        await registry.recordTransfer(sourceID: source.id)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts.count == 1)

        await registry.recordTransfer(sourceID: source.id)
        await registry.invalidateSession(for: source)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts.count == 2)

        await registry.recordTransfer(sourceID: source.id)
        await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await probe.hosts == ["lan.invalid", "lan.invalid", "lan.invalid"])
    }

    @Test func networkFailureAfterTransferStillProbesIndependently() async throws {
        let runtime = SourceConnectionRuntime()
        let probe = RoutingProbe()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { endpoint in
            let attempt = await probe.record(endpoint.host)
            if endpoint.host == "lan.invalid", attempt > 1 { throw URLError(.cannotConnectToHost) }
        })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let prepared = try await registry.resolveForPreparation(for: song, source: source, credential: nil)
        #expect(prepared.stream.url.host == "lan.invalid")
        #expect(await registry.sessionEpoch(for: source.id) == prepared.sessionEpoch)
        #expect(await registry.routeGeneration() == prepared.routeGeneration)

        await registry.recordTransfer(sourceID: source.id)
        await resolver.failNext(URLError(.networkConnectionLost))
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "wan.invalid")
        #expect(await probe.hosts == ["lan.invalid", "lan.invalid", "wan.invalid"])
        #expect(await resolver.hosts == ["lan.invalid", "lan.invalid", "wan.invalid"])
        // The stream prepared on the retired route is no longer current.
        #expect(await registry.sessionEpoch(for: source.id) != prepared.sessionEpoch)
    }

    @Test func preparedResolutionStaysCurrentUntilTheSessionIsReset() async throws {
        let runtime = SourceConnectionRuntime()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { _ in })
        let resolver = RoutingResolver()
        await registry.register(resolver, for: [.navidrome])
        let source = makeSource(type: .navidrome)
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let prepared = try await registry.resolveForPreparation(for: song, source: source, credential: nil)
        _ = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(await registry.sessionEpoch(for: source.id) == prepared.sessionEpoch)
        await registry.invalidateSession(for: source)
        #expect(await registry.sessionEpoch(for: source.id) != prepared.sessionEpoch)
    }

    @Test func loginCutShortByAnotherCallersRouteChangeIsRetriedOnce() async throws {
        let runtime = SourceConnectionRuntime()
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { _ in })
        let source = makeSource()
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        // While the first login is in flight, a resolve after a network change resets the
        // session under it. The account is fine, so this must not surface as "sign in again".
        let resolver = InterruptedLoginResolver {
            await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: true)
            _ = try? await registry.streamURL(for: song, source: source, credential: nil)
        }
        await registry.register(resolver, for: [.smb])
        let result = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(result.host == "lan.invalid")
        #expect(await resolver.calls == 3)
    }

    @Test func externalInvalidationDuringLoginStillReportsAuthentication() async throws {
        let registry = StreamResolverRegistry(runtime: SourceConnectionRuntime(), endpointProbe: { _ in })
        let source = makeSource()
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        // Credentials changed or the source signed out: never log in again with the old ones,
        // even if a route reset happened as well.
        let resolver = InterruptedLoginResolver {
            await registry.invalidateSession(for: source)
            _ = try? await registry.streamURL(for: song, source: source, credential: nil)
        }
        await registry.register(resolver, for: [.smb])
        do {
            _ = try await registry.streamURL(for: song, source: source, credential: nil)
            Issue.record("Expected the authentication error")
        } catch { #expect((error as? URLError)?.code == .userAuthenticationRequired) }
        #expect(await resolver.calls == 2)
    }

    @Test func palveniConnectDeadLoopbackPortInvalidatesAndRetriesOnFreshPort() async throws {
        let runtime = SourceConnectionRuntime()
        let ports = RebindingPalveniPorts(ports: [53538, 54123])
        let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { _ in })
        await registry.setPalveniConnectPorts(ports)
        let resolver = LoopbackPortTrackingResolver(deadPort: 53538)
        await registry.register(resolver, for: [.navidrome])
        let source = MusicSource(
            id: UUID().uuidString,
            name: "Home Navidrome",
            type: .navidrome,
            palveniConnect: PalveniConnectBinding(
                controlURL: "https://connect.example.com",
                nodeID: "node-1",
                nodeName: "Home NAS",
                serviceID: "navidrome",
                serviceName: "Navidrome",
                scheme: "http"
            )
        )
        let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)
        let initialEpoch = await registry.sessionEpoch(for: source.id)

        let resolved = try await registry.streamURL(for: song, source: source, credential: nil)
        #expect(resolved.port == 54123)
        #expect(await ports.invalidatedPorts == [53538])
        #expect(await resolver.seenPorts == [53538, 54123])
        #expect(await registry.sessionEpoch(for: source.id) > initialEpoch)
    }

    @Test func unprovenLocalCollisionOrTUNTimedOutFailsOverToPalveniConnectAndBacksOffLAN() async throws {
        let localErrors: [any Error] = [
            URLError(.timedOut),
            HTTPResponseFailure(statusCode: 404),
            HTTPResponseFailure(statusCode: 401),
            StreamResolveError.authFailed,
            DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "captive portal HTML")),
        ]
        for localError in localErrors {
            let runtime = SourceConnectionRuntime()
            await runtime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: false)
            let ports = RebindingPalveniPorts(ports: [54321])
            let registry = StreamResolverRegistry(runtime: runtime, endpointProbe: { _ in })
            await registry.setPalveniConnectPorts(ports)
            let resolver = RoutingResolver()
            await resolver.failNext(localError)
            await registry.register(resolver, for: [.navidrome])
            let source = MusicSource(
                id: UUID().uuidString,
                name: "Home Navidrome",
                type: .navidrome,
                connectionConfiguration: .init(
                    localEndpoint: .init(host: "192.168.0.50", port: 4533, useSsl: false)
                ),
                palveniConnect: PalveniConnectBinding(
                    controlURL: "https://signal.netok.cn",
                    nodeID: "d_home",
                    nodeName: "Home Node",
                    serviceID: "navidrome",
                    serviceName: "Navidrome",
                    scheme: "http"
                )
            )
            let song = Song(id: "song", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: source.id)

            let first = try await registry.streamURL(for: song, source: source, credential: nil)
            #expect(first.host == "127.0.0.1")
            #expect(await runtime.activeKind(for: source.id) == .palveniConnect)
            #expect(await runtime.isLocalRouteBackedOff(for: source.id))
            #expect(await resolver.hosts == ["192.168.0.50", "127.0.0.1"])

            // Subsequent resolution on the same external Wi-Fi skips the colliding LAN host completely.
            let second = try await registry.streamURL(for: song, source: source, credential: nil)
            #expect(second.host == "127.0.0.1")
            #expect(await resolver.hosts == ["192.168.0.50", "127.0.0.1", "127.0.0.1"])
        }
    }

    @Test func unanchoredOrAlreadyProvenLocalAuthFailureStopsImmediatelyWithoutRetrying() async {
        // 1. Source without Palveni Connect (LAN + DDNS only): 401 on LAN must NOT replay credentials against WAN.
        let unanchoredRuntime = SourceConnectionRuntime()
        await unanchoredRuntime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: false)
        let unanchoredRegistry = StreamResolverRegistry(runtime: unanchoredRuntime, endpointProbe: { _ in })
        let unanchoredResolver = RoutingResolver()
        await unanchoredResolver.failNext(HTTPResponseFailure(statusCode: 401))
        await unanchoredRegistry.register(unanchoredResolver, for: [.navidrome])
        let ddnsSource = makeSource(type: .navidrome)
        let song = Song(id: "s", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: ddnsSource.id)

        await #expect(throws: HTTPResponseFailure.self) {
            _ = try await unanchoredRegistry.streamURL(for: song, source: ddnsSource, credential: nil)
        }
        #expect(await unanchoredResolver.hosts == ["lan.invalid"])

        // 2. Source with Palveni Connect whose LAN route was ALREADY proven active on this Wi-Fi: 401 stops immediately.
        let provenRuntime = SourceConnectionRuntime()
        await provenRuntime.observeNetworkPath(prefersLocalNetwork: true, pathChanged: false)
        let ports = RebindingPalveniPorts(ports: [54322])
        let provenRegistry = StreamResolverRegistry(runtime: provenRuntime, endpointProbe: { _ in })
        await provenRegistry.setPalveniConnectPorts(ports)
        let provenResolver = RoutingResolver()
        await provenRegistry.register(provenResolver, for: [.navidrome])
        let anchoredSource = MusicSource(
            id: UUID().uuidString,
            name: "Home Navidrome",
            type: .navidrome,
            connectionConfiguration: .init(
                localEndpoint: .init(host: "192.168.0.50", port: 4533, useSsl: false)
            ),
            palveniConnect: PalveniConnectBinding(
                controlURL: "https://signal.netok.cn",
                nodeID: "d_home",
                nodeName: "Home Node",
                serviceID: "navidrome",
                serviceName: "Navidrome",
                scheme: "http"
            )
        )
        let anchoredSong = Song(id: "s2", title: "T", fileFormat: .flac, filePath: "/s.flac", sourceID: anchoredSource.id)
        let initial = try? await provenRegistry.streamURL(for: anchoredSong, source: anchoredSource, credential: nil)
        #expect(initial?.host == "192.168.0.50")
        #expect(await provenRuntime.activeKind(for: anchoredSource.id) == .localAddress)

        await provenResolver.failNext(HTTPResponseFailure(statusCode: 401))
        await #expect(throws: HTTPResponseFailure.self) {
            _ = try await provenRegistry.streamURL(for: anchoredSong, source: anchoredSource, credential: nil)
        }
        #expect(await provenResolver.hosts == ["192.168.0.50", "192.168.0.50"])
    }

    private func makeSource(type: MusicSourceType = .smb) -> MusicSource {
        MusicSource(id: UUID().uuidString, name: "NAS", type: type,
                    connectionConfiguration: .init(
                        localEndpoint: .init(host: "lan.invalid", port: 445, useSsl: false),
                        publicEndpoint: .init(host: "wan.invalid", port: 445, useSsl: false)))
    }
}

private actor RoutingProbe {
    private(set) var hosts: [String] = []
    @discardableResult
    func record(_ host: String) -> Int {
        hosts.append(host)
        return hosts.filter { $0 == host }.count
    }
}

private final class RoutingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000

    var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        value += seconds
        lock.unlock()
    }
}

private actor RoutingResolver: StreamResolver {
    var hosts: [String] = []
    private var error: (any Error)?
    func failNext(_ error: any Error) { self.error = error }
    func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        hosts.append(source.host ?? "")
        if let error {
            self.error = nil
            throw error
        }
        return URL(string: "https://\(source.host!)/stream")!
    }
}

/// The first call stands for a login that is cancelled by a session reset while in flight.
private actor InterruptedLoginResolver: StreamResolver {
    private(set) var calls = 0
    private let interrupt: @Sendable () async -> Void
    init(interrupt: @escaping @Sendable () async -> Void) { self.interrupt = interrupt }
    func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        calls += 1
        if calls == 1 {
            await interrupt()
            throw URLError(.userAuthenticationRequired)
        }
        return URL(string: "https://\(source.host!)/stream")!
    }
}

private actor RebindingPalveniPorts: PalveniConnectPortProvider {
    private var ports: [UInt16]
    private var currentIndex = 0
    private(set) var invalidatedPorts: [UInt16] = []

    init(ports: [UInt16]) {
        self.ports = ports
    }

    func loopbackPort(for binding: PalveniConnectBinding) async throws -> UInt16 {
        ports[min(currentIndex, ports.count - 1)]
    }

    func invalidateLoopbackPort(_ port: UInt16, for binding: PalveniConnectBinding) async {
        invalidatedPorts.append(port)
        if ports[min(currentIndex, ports.count - 1)] == port, currentIndex + 1 < ports.count {
            currentIndex += 1
        }
    }
}

private actor LoopbackPortTrackingResolver: StreamResolver {
    let deadPort: Int
    private(set) var seenPorts: [Int] = []

    init(deadPort: Int) {
        self.deadPort = deadPort
    }

    func streamURL(for song: Song, source: MusicSource, credential: SourceCredential?) async throws -> URL {
        let port = source.port ?? 0
        seenPorts.append(port)
        if port == deadPort {
            throw NSError(
                domain: NSURLErrorDomain,
                code: URLError.Code.cannotConnectToHost.rawValue,
                userInfo: [
                    "_kCFStreamErrorDomainKey": 1,
                    "_kCFStreamErrorCodeKey": Int(ECONNREFUSED),
                    NSURLErrorFailingURLErrorKey: URL(string: "http://127.0.0.1:\(port)/rest/ping.view")!,
                ]
            )
        }
        return URL(string: "http://127.0.0.1:\(port)/rest/stream.view")!
    }
}
