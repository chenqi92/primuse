import XCTest
@testable import PrimuseKit

final class SourceCustomHeadersTests: XCTestCase {
    // 固定的假值:断言只看有没有、等不等,从不把值打印出来。
    private let idName = "CF-Access-Client-Id"
    private let idValue = "fake-id-0001"
    private let secretName = "CF-Access-Client-Secret"
    private let secretValue = "fake-secret-0001"

    private func header(_ name: String, _ value: String) -> SourceCustomHeader {
        SourceCustomHeader(name: name, value: value)
    }

    private func origin(_ raw: String) -> NetworkEndpointIdentity {
        NetworkEndpointIdentity(rawValue: raw)!
    }

    private func makeStore() -> SourceCustomHeaderStore {
        let store = SourceCustomHeaderStore()
        store.register(
            sourceID: "a",
            origins: [origin("https://music.example.com")],
            headers: [header(idName, idValue), header(secretName, secretValue)]
        )
        return store
    }

    private func request(_ url: String, headers: [String: String] = [:]) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    // MARK: 注册表

    func testAppliesHeadersOnlyOnTheRegisteredOrigin() {
        let store = makeStore()
        let own = store.normalizing(request("https://music.example.com/rest/ping.view"))
        XCTAssertEqual(own.value(forHTTPHeaderField: idName), idValue)
        XCTAssertEqual(own.value(forHTTPHeaderField: secretName), secretValue)
        for other in [
            "https://other.example.com/x",
            "https://music.example.com:8443/x",
            "http://music.example.com/x",
            "http://music.example.com:80/x",
        ] {
            let result = store.normalizing(request(other))
            XCTAssertNil(result.value(forHTTPHeaderField: idName), other)
            XCTAssertNil(result.value(forHTTPHeaderField: secretName), other)
        }
    }

    func testNeverOverridesAHeaderTheRequestAlreadyCarries() {
        let store = makeStore()
        let result = store.normalizing(
            request("https://music.example.com/x", headers: [idName.lowercased(): "connector-own"])
        )
        XCTAssertEqual(result.value(forHTTPHeaderField: idName), "connector-own")
        XCTAssertEqual(result.value(forHTTPHeaderField: secretName), secretValue)
    }

    func testARedirectAwayFromTheSourceDropsItsHeadersButOnlyWhenNameAndValueMatch() {
        let store = makeStore()
        let carried = request("https://cdn.example.net/file", headers: [
            idName: idValue,
            secretName: "someone-elses-value",
            "Authorization": "Bearer fake-own-token",
        ])
        let result = store.normalizing(carried, redirectedFrom: URL(string: "https://music.example.com/rest/stream.view"))
        XCTAssertNil(result.value(forHTTPHeaderField: idName))
        XCTAssertEqual(result.value(forHTTPHeaderField: secretName), "someone-elses-value")
        XCTAssertEqual(result.value(forHTTPHeaderField: "Authorization"), "Bearer fake-own-token")
    }

    func testARedirectInsideTheSourceKeepsItsHeaders() {
        let store = makeStore()
        store.register(
            sourceID: "two-routes",
            origins: [origin("http://192.168.1.20:4533"), origin("https://home.example.org")],
            headers: [header("X-Gate", "fake-gate")]
        )
        let samePlace = store.normalizing(
            request("https://music.example.com/other", headers: [idName: idValue]),
            redirectedFrom: URL(string: "https://music.example.com/rest/ping.view")
        )
        XCTAssertEqual(samePlace.value(forHTTPHeaderField: idName), idValue)
        XCTAssertEqual(samePlace.value(forHTTPHeaderField: secretName), secretValue)
        // 同一个源的另一条线路也是它自己的源站。
        let otherRoute = store.normalizing(
            request("https://home.example.org/rest/ping.view", headers: ["X-Gate": "fake-gate"]),
            redirectedFrom: URL(string: "http://192.168.1.20:4533/rest/ping.view")
        )
        XCTAssertEqual(otherRoute.value(forHTTPHeaderField: "X-Gate"), "fake-gate")
    }

    func testAnUnknownPreviousHopOrAnUnknownDestinationIsTreatedAsTheWorstCase() {
        let store = makeStore()
        let carried = request("https://cdn.example.net/file", headers: [secretName: secretValue])
        XCTAssertNil(store.normalizing(carried, redirectedFrom: nil).value(forHTTPHeaderField: secretName))
        var noHost = URLRequest(url: URL(string: "file:///tmp/x")!)
        noHost.setValue(secretValue, forHTTPHeaderField: secretName)
        XCTAssertNil(
            store.normalizing(noHost, redirectedFrom: URL(string: "https://music.example.com/a"))
                .value(forHTTPHeaderField: secretName)
        )
    }

    /// 别的源自己设的头可能和某个源的自定义头同名同值(反向代理的 Basic 认证和另一台 WebDAV
    /// 用同一组账号)。它不是从那个源带过来的,不能被当成泄漏摘掉。
    func testAnotherSourcesOwnIdenticalHeaderIsLeftAlone() {
        let store = SourceCustomHeaderStore()
        store.register(
            sourceID: "proxied",
            origins: [origin("https://music.example.com")],
            headers: [header("Authorization", "Basic ZmFrZTpmYWtl")]
        )
        let own = ["Authorization": "Basic ZmFrZTpmYWtl"]
        let fresh = store.normalizing(request("https://dav.example.org/library/a.flac", headers: own))
        XCTAssertEqual(fresh.value(forHTTPHeaderField: "Authorization"), "Basic ZmFrZTpmYWtl")
        let hop = store.normalizing(
            request("https://dav.example.org/library/b.flac", headers: own),
            redirectedFrom: URL(string: "https://dav.example.org/library/a.flac")
        )
        XCTAssertEqual(hop.value(forHTTPHeaderField: "Authorization"), "Basic ZmFrZTpmYWtl")
        // 真从那个源跳出来的,照摘。
        let leaked = store.normalizing(
            request("https://dav.example.org/library/a.flac", headers: own),
            redirectedFrom: URL(string: "https://music.example.com/rest/stream.view")
        )
        XCTAssertNil(leaked.value(forHTTPHeaderField: "Authorization"))
    }

    func testTwoSourcesOnOneOriginBothApplyAndNeitherLeaksToTheOther() {
        let store = makeStore()
        store.register(
            sourceID: "b",
            origins: [origin("https://music.example.com"), origin("https://second.example.com")],
            headers: [header("X-Tenant", "fake-tenant")]
        )
        let shared = store.normalizing(request("https://music.example.com/x"))
        XCTAssertEqual(shared.value(forHTTPHeaderField: idName), idValue)
        XCTAssertEqual(shared.value(forHTTPHeaderField: "X-Tenant"), "fake-tenant")
        let second = store.normalizing(request("https://second.example.com/x"))
        XCTAssertNil(second.value(forHTTPHeaderField: idName))
        XCTAssertEqual(second.value(forHTTPHeaderField: "X-Tenant"), "fake-tenant")
    }

    func testUnregisterRemovesEverythingForThatSource() {
        let store = makeStore()
        store.unregister(sourceID: "a")
        XCTAssertTrue(store.isEmpty)
        let result = store.normalizing(request("https://music.example.com/x"))
        XCTAssertNil(result.value(forHTTPHeaderField: idName))
        XCTAssertTrue(store.headers(for: URL(string: "https://music.example.com/x")).isEmpty)
    }

    func testNormalizingIsIdempotent() {
        let store = makeStore()
        for url in ["https://music.example.com/x", "https://cdn.example.net/x"] {
            let once = store.normalizing(request(url, headers: [idName: idValue]))
            let twice = store.normalizing(once)
            XCTAssertEqual(once.allHTTPHeaderFields, twice.allHTTPHeaderFields, url)
            XCTAssertEqual(once.url, twice.url)
            let previous = URL(string: "https://music.example.com/a")
            let hop = store.normalizing(request(url, headers: [idName: idValue]), redirectedFrom: previous)
            XCTAssertEqual(
                store.normalizing(hop, redirectedFrom: previous).allHTTPHeaderFields, hop.allHTTPHeaderFields, url
            )
        }
    }

    func testDescriptionsNeverContainValues() {
        let value = header(secretName, secretValue)
        XCTAssertFalse(value.description.contains(secretValue))
        XCTAssertFalse(value.debugDescription.contains(secretValue))
        XCTAssertFalse("\(value)".contains(secretValue))
        let stream = ResolvedStream(
            url: URL(string: "https://music.example.com/x")!,
            headers: [secretName: secretValue]
        )
        XCTAssertFalse("\(stream)".contains(secretValue))
        XCTAssertTrue("\(stream)".contains(secretName))
    }

    // MARK: 源站集合

    func testOriginsAreDirectional() {
        let https = MusicSource(
            id: "https-source", name: "S", type: .navidrome, host: "music.example.com", port: 443, useSsl: true
        )
        let httpsOrigins = SourceCustomHeaders.origins(for: https)
        XCTAssertEqual(httpsOrigins, [origin("https://music.example.com")])
        XCTAssertFalse(httpsOrigins.contains(origin("http://music.example.com")))
        XCTAssertFalse(httpsOrigins.contains(origin("https://music.example.com:8443")))

        let http = MusicSource(
            id: "http-source", name: "S", type: .navidrome, host: "music.example.com", port: 80, useSsl: false
        )
        let httpOrigins = SourceCustomHeaders.origins(for: http)
        XCTAssertTrue(httpOrigins.contains(origin("http://music.example.com")))
        XCTAssertTrue(httpOrigins.contains(origin("https://music.example.com")))

        let customPort = MusicSource(
            id: "port-source", name: "S", type: .navidrome, host: "music.example.com", port: 4533, useSsl: false
        )
        XCTAssertEqual(SourceCustomHeaders.origins(for: customPort), [origin("http://music.example.com:4533")])
    }

    func testOriginsIncludeEveryConfiguredEndpoint() {
        let configuration = SourceConnectionConfiguration(
            localEndpoint: SourceConnectionEndpoint(host: "192.168.1.5", port: 4533, useSsl: false),
            publicEndpoint: SourceConnectionEndpoint(host: "music.example.com", port: 443, useSsl: true),
            additionalEndpoints: [
                SourceConnectionAlternative(endpoint: SourceConnectionEndpoint(host: "alt.example.org", port: 8443, useSsl: true)),
            ]
        )
        let source = MusicSource(
            id: "multi", name: "S", type: .navidrome, connectionConfiguration: configuration
        )
        let origins = SourceCustomHeaders.origins(for: source)
        XCTAssertTrue(origins.contains(origin("http://192.168.1.5:4533")))
        XCTAssertTrue(origins.contains(origin("https://music.example.com")))
        XCTAssertTrue(origins.contains(origin("https://alt.example.org:8443")))
        XCTAssertEqual(origins.count, 3)
    }

    func testRegisterIgnoresTypesWithoutTheFeature() {
        let jellyfin = MusicSource(id: "jf-\(UUID().uuidString)", name: "J", type: .jellyfin, host: "jf.example.com")
        SourceCustomHeaders.register(source: jellyfin, headers: [header(idName, idValue)])
        XCTAssertTrue(SourceCustomHeaderStore.shared.headers(for: URL(string: "https://jf.example.com/")).isEmpty)
        XCTAssertFalse(SourceCustomHeaders.isSupported(for: .jellyfin))
        XCTAssertTrue(SourceCustomHeaders.isSupported(for: .navidrome))
    }

    // MARK: 校验

    func testValidationTable() {
        let long = String(repeating: "a", count: 129)
        let table: [(String, String, SourceCustomHeaders.Violation?)] = [
            ("CF-Access-Client-Id", "abc", nil),
            ("X_Custom.Header~1", "", nil),
            ("", "v", .emptyName),
            ("Bad Name", "v", .invalidName),
            ("Bad:Name", "v", .invalidName),
            (":authority", "v", .invalidName),
            ("Näme", "v", .invalidName),
            (long, "v", .nameTooLong),
            ("Host", "v", .reservedName),
            ("content-length", "1", .reservedName),
            ("Transfer-Encoding", "chunked", .reservedName),
            ("Connection", "close", .reservedName),
            ("Upgrade", "h2c", .reservedName),
            ("TE", "trailers", .reservedName),
            ("Expect", "100-continue", .reservedName),
            ("Range", "bytes=0-1", .reservedName),
            ("If-Range", "x", .reservedName),
            ("Proxy-Authorization", "x", .reservedName),
            ("Proxy-Connection", "x", .reservedName),
            ("X-A", "line1\r\nInjected: 1", .invalidValue),
            ("X-A", "line1\nline2", .invalidValue),
            ("X-A", "nul\u{0}byte", .invalidValue),
            ("X-A", String(repeating: "v", count: 4_097), .valueTooLong),
            ("X-A", String(repeating: "v", count: 4_096), nil),
        ]
        for (name, value, expected) in table {
            XCTAssertEqual(SourceCustomHeaders.violation(name: name, value: value), expected, name)
        }
        XCTAssertEqual(SourceCustomHeaders.trimmedValue("  v \t"), "v")
    }

    func testDuplicateNamesIgnoreCaseAndTheLimitIsSixteen() {
        let rows = [header("X-A", "1"), header("x-a", "2"), header("X-B", "3")]
        XCTAssertEqual(SourceCustomHeaders.violations(for: rows), [1: .duplicateName])
        let many = (0..<17).map { header("X-\($0)", "v") }
        XCTAssertEqual(SourceCustomHeaders.violations(for: many), [16: .tooManyHeaders])
        XCTAssertTrue(SourceCustomHeaders.violations(for: Array(many.prefix(16))).isEmpty)
    }

    func testEncodeDecodeRoundTripAndDropsCorruptedEntries() throws {
        let headers = [header(idName, idValue), header(secretName, "  \(secretValue)  ")]
        let json = try XCTUnwrap(SourceCustomHeaders.encode(SourceCustomHeaders.normalized(headers)))
        XCTAssertEqual(
            SourceCustomHeaders.decode(json),
            [header(idName, idValue), header(secretName, secretValue)]
        )
        XCTAssertNil(SourceCustomHeaders.encode([]))
        XCTAssertEqual(SourceCustomHeaders.decode(nil), [])
        XCTAssertEqual(SourceCustomHeaders.decode("not json"), [])
        let tampered = #"[{"name":"X-A","value":"a\r\nInjected: 1"},{"name":"Host","value":"evil"},{"name":"X-Ok","value":"ok"}]"#
        XCTAssertEqual(SourceCustomHeaders.decode(tampered), [header("X-Ok", "ok")])
    }

    func testCredentialBundleCarriesTheJSONAndSourceRecordsDoNot() throws {
        let json = try XCTUnwrap(SourceCustomHeaders.encode([header(idName, idValue)]))
        var entry = CredentialEntry(username: "u", password: "p")
        entry.extra[SourceCustomHeaders.credentialExtraKey] = json
        let bundle = CredentialBundle(entries: ["s1": entry])
        let decoded = try XCTUnwrap(CredentialBundle.decode(try bundle.jsonData()))
        let credential = try XCTUnwrap(decoded.credential(for: "s1", defaultUsername: nil))
        XCTAssertEqual(SourceCustomHeaders.decode(credential.extra[SourceCustomHeaders.credentialExtraKey]), [header(idName, idValue)])

        // MusicSource 的编码(sources.json 与 CloudKit 载荷)里没有名字也没有值。
        let source = MusicSource(id: "s1", name: "N", type: .navidrome, host: "music.example.com")
        SourceCustomHeaders.register(source: source, headers: [header(idName, idValue)])
        defer { SourceCustomHeaderStore.shared.unregister(sourceID: "s1") }
        let encoded = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
        XCTAssertFalse(encoded.contains(idName))
        XCTAssertFalse(encoded.contains(idValue))
    }

    // MARK: 重定向

    private func redirect(from: String, to: String, status: Int = 302) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: from)!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Location": to]
        )!
    }

    func testRedirectPoliciesDropTheHeadersOnAnotherHostAndKeepThemOnTheSameEndpoint() {
        let shared = SourceCustomHeaderStore.shared
        shared.register(
            sourceID: "redirect-test",
            origins: [origin("https://music.example.com")],
            headers: [header(idName, idValue)]
        )
        defer { shared.unregister(sourceID: "redirect-test") }
        let original = request("https://music.example.com/rest/stream.view", headers: [idName: idValue])

        let sameMedia = HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: original, response: redirect(from: "https://music.example.com/a", to: "/b")
        )
        XCTAssertEqual(sameMedia?.value(forHTTPHeaderField: idName), idValue)
        let sameAPI = HTTPRedirectRequestPolicy.redirectedRequest(
            from: original, response: redirect(from: "https://music.example.com/a", to: "/b")
        )
        XCTAssertEqual(sameAPI?.value(forHTTPHeaderField: idName), idValue)

        let crossMedia = HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: original, response: redirect(from: "https://music.example.com/a", to: "https://cdn.example.net/file")
        )
        XCTAssertNotNil(crossMedia)
        XCTAssertNil(crossMedia?.value(forHTTPHeaderField: idName))
        XCTAssertEqual(crossMedia?.url?.host, "cdn.example.net")

        // 同主机别的端口:媒体策略允许跳,但这个端口不是配置过的源站,头不能跟过去。
        let otherPort = HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: original, response: redirect(from: "https://music.example.com/a", to: "https://music.example.com:9443/f")
        )
        XCTAssertNotNil(otherPort)
        XCTAssertNil(otherPort?.value(forHTTPHeaderField: idName))
    }

    func testSessionRedirectDelegateNormalizesTheProposedRequest() {
        let shared = SourceCustomHeaderStore.shared
        shared.register(
            sourceID: "delegate-test",
            origins: [origin("https://music.example.com")],
            headers: [header(idName, idValue)]
        )
        defer { shared.unregister(sourceID: "delegate-test") }
        let delegate = SourceCustomHeaderRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://music.example.com/a")!)
        let response = redirect(from: "https://music.example.com/a", to: "https://cdn.example.net/f")
        final class Box: @unchecked Sendable { var request: URLRequest? }
        let box = Box()
        delegate.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: request("https://cdn.example.net/f", headers: [idName: idValue])
        ) { box.request = $0 }
        XCTAssertNotNil(box.request)
        XCTAssertNil(box.request?.value(forHTTPHeaderField: idName))
    }

    // MARK: 探测

    func testStrictProbeNeverBuildsARequestForPlainHTTPAndOnlyHeadersHTTPS() {
        let headers = [header(idName, idValue)]
        let http = SourceEndpointResolver.Probe(
            url: URL(string: "http://music.example.com/rest/ping.view")!, method: "GET", timeout: 5, maximumBodyBytes: 1_024
        )
        XCTAssertNil(SourceEndpointStrictProbeSession.request(for: http, headers: headers))
        let https = SourceEndpointResolver.Probe(
            url: URL(string: "https://music.example.com/rest/ping.view")!, method: "GET", timeout: 5, maximumBodyBytes: 1_024
        )
        let built = SourceEndpointStrictProbeSession.request(for: https, headers: headers)
        XCTAssertEqual(built?.value(forHTTPHeaderField: idName), idValue)
    }

    func testStrictProbeLoaderFailsPlainHTTPWithoutSendingAnything() async {
        let session = SourceEndpointStrictProbeSession(headers: [header(idName, idValue)])
        let probe = SourceEndpointResolver.Probe(
            url: URL(string: "http://music.example.com/rest/ping.view")!, method: "GET", timeout: 5, maximumBodyBytes: 1_024
        )
        do {
            _ = try await session.loader()(probe)
            XCTFail("a plain HTTP probe must not run with custom headers")
        } catch let failure as SourceServiceProbeFailure {
            XCTAssertEqual(failure.reason, .connectionFailed)
        } catch {
            XCTFail("unexpected error type")
        }
    }

    // MARK: 播放头

    func testResolvedStreamHeadersAreAttachedForTheSourceOriginOnly() {
        let shared = SourceCustomHeaderStore.shared
        shared.register(
            sourceID: "resolved-test",
            origins: [origin("https://music.example.com")],
            headers: [header(idName, idValue)]
        )
        defer { shared.unregister(sourceID: "resolved-test") }
        let own = StreamResolverRegistry.attachingCustomHeaders(
            to: ResolvedStream(url: URL(string: "https://music.example.com/rest/stream.view")!, headers: ["X-Own": "1"])
        )
        XCTAssertEqual(own.headers[idName], idValue)
        XCTAssertEqual(own.headers["X-Own"], "1")
        let cdn = StreamResolverRegistry.attachingCustomHeaders(
            to: ResolvedStream(url: URL(string: "https://cdn.example.net/file")!)
        )
        XCTAssertTrue(cdn.headers.isEmpty)
    }

    func testCredentialExtraRegistersHeadersForTheSource() throws {
        let source = MusicSource(
            id: "extra-test", name: "N", type: .navidrome, host: "music.example.com", port: 443, useSsl: true
        )
        defer { SourceCustomHeaderStore.shared.unregister(sourceID: "extra-test") }
        let json = try XCTUnwrap(SourceCustomHeaders.encode([header(idName, idValue)]))
        StreamResolverRegistry.registerCustomHeaders(
            source: source,
            credential: SourceCredential(extra: [SourceCustomHeaders.credentialExtraKey: json])
        )
        XCTAssertEqual(
            SourceCustomHeaderStore.shared.headers(for: URL(string: "https://music.example.com/x")),
            [idName: idValue]
        )
        // 凭据里没有这一项时只登记不注销(手机与 Mac 的凭据对象本来就不带它)。
        StreamResolverRegistry.registerCustomHeaders(source: source, credential: SourceCredential())
        XCTAssertFalse(SourceCustomHeaderStore.shared.headers(for: URL(string: "https://music.example.com/x")).isEmpty)
    }

    func testDLNARouteNeverHandsAHeaderProtectedURLToTheRenderer() {
        let lan = URL(string: "http://192.168.1.5:4533/rest/stream.view")!
        func route(_ canProxy: Bool, headers: Bool, direct: URL? = lan) -> DLNACastDeliveryRoute {
            DLNACastDeliveryPolicy.route(
                directHTTPURL: direct, isTranscoded: false, usesAlternateTLSIdentity: false,
                supportsRangeStreaming: canProxy, fileSize: canProxy ? 1_000 : 0,
                isDiscImageTrack: false, isStreamDescriptor: false, requiresCustomHeaders: headers
            )
        }
        XCTAssertEqual(route(true, headers: false), .directHTTP(lan))
        XCTAssertEqual(route(true, headers: true), .proxyRangeStream)
        XCTAssertEqual(route(false, headers: true), .unavailableWithoutProxy)
        XCTAssertEqual(route(false, headers: false), .directHTTP(lan))
        XCTAssertEqual(route(false, headers: false, direct: nil), .fallbackResolvedURL)
    }

    func testAuthenticatedRedirectPolicyStripsSensitiveHeadersCrossOriginAndRejectsHTTPSDowngrade() {
        let sensitiveHeaders = [
            "Authorization": "Bearer secret-token",
            "Proxy-Authorization": "Basic proxy-secret",
            "Cookie": "sid=topsecret",
            "Referer": "https://nas.example.com/private/track",
            "Range": "bytes=0-1023",
        ]

        // Every standard redirect code strips Authorization, Proxy-Authorization, Cookie, Referer cross-origin.
        for status in [301, 302, 303, 307, 308] {
            let fromURL = URL(string: "https://nas.example.com/dav/song.flac")!
            let toURL = URL(string: "https://cdn.other.net/presigned?sig=abc")!
            let response = HTTPURLResponse(
                url: fromURL,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": toURL.absoluteString]
            )!
            let sanitized = HTTPAuthenticatedRedirectPolicy.sanitizedRedirectRequest(
                from: request(fromURL.absoluteString, headers: sensitiveHeaders),
                response: response,
                newRequest: request(toURL.absoluteString, headers: sensitiveHeaders)
            )
            XCTAssertNotNil(sanitized, "status \(status) cross-origin HTTPS redirect should succeed")
            XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Proxy-Authorization"))
            XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(sanitized?.value(forHTTPHeaderField: "Referer"))
            XCTAssertEqual(sanitized?.value(forHTTPHeaderField: "Range"), "bytes=0-1023")
        }

        // Different port on same host is cross-origin and must strip sensitive headers.
        let crossPortResp = HTTPURLResponse(
            url: URL(string: "https://nas.example.com:5006/a")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://nas.example.com:8443/b"]
        )!
        let crossPort = HTTPAuthenticatedRedirectPolicy.sanitizedRedirectRequest(
            from: request("https://nas.example.com:5006/a", headers: sensitiveHeaders),
            response: crossPortResp,
            newRequest: request("https://nas.example.com:8443/b", headers: sensitiveHeaders)
        )
        XCTAssertNotNil(crossPort)
        XCTAssertNil(crossPort?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(crossPort?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(crossPort?.value(forHTTPHeaderField: "Referer"))

        // Same-origin preserves Authorization / Cookie / Referer.
        let sameOriginResp = HTTPURLResponse(
            url: URL(string: "https://nas.example.com/old")!,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://nas.example.com/new"]
        )!
        let sameOrigin = HTTPAuthenticatedRedirectPolicy.sanitizedRedirectRequest(
            from: request("https://nas.example.com/old", headers: sensitiveHeaders),
            response: sameOriginResp,
            newRequest: request("https://nas.example.com/new", headers: sensitiveHeaders)
        )
        XCTAssertEqual(sameOrigin?.value(forHTTPHeaderField: "Authorization"), "Bearer secret-token")
        XCTAssertEqual(sameOrigin?.value(forHTTPHeaderField: "Cookie"), "sid=topsecret")
        XCTAssertEqual(sameOrigin?.value(forHTTPHeaderField: "Referer"), "https://nas.example.com/private/track")

        // HTTPS -> HTTP downgrades are rejected (both same-host and cross-host).
        for target in ["http://nas.example.com/plain", "http://cdn.other.net/plain"] {
            let downgradeResp = HTTPURLResponse(
                url: URL(string: "https://nas.example.com/secure")!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target]
            )!
            XCTAssertNil(
                HTTPAuthenticatedRedirectPolicy.sanitizedRedirectRequest(
                    from: request("https://nas.example.com/secure", headers: sensitiveHeaders),
                    response: downgradeResp,
                    newRequest: request(target, headers: sensitiveHeaders)
                ),
                "HTTPS -> HTTP downgrade to \(target) must be rejected"
            )
        }

        // Redirect hop count is bounded via SourceCustomHeaderRedirectDelegate.
        let delegate = SourceCustomHeaderRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URL(string: "https://nas.example.com/start")!)
        for hop in 0..<HTTPAuthenticatedRedirectPolicy.maximumRedirects {
            let resp = HTTPURLResponse(
                url: URL(string: "https://nas.example.com/hop-\(hop)")!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://cdn.other.net/hop-\(hop + 1)"]
            )!
            final class Box: @unchecked Sendable { var request: URLRequest? }
            let box = Box()
            delegate.urlSession(
                session, task: task, willPerformHTTPRedirection: resp,
                newRequest: request("https://cdn.other.net/hop-\(hop + 1)", headers: sensitiveHeaders)
            ) { box.request = $0 }
            XCTAssertNotNil(box.request)
            XCTAssertNil(box.request?.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(box.request?.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(box.request?.value(forHTTPHeaderField: "Referer"))
        }
        let overflowResp = HTTPURLResponse(
            url: URL(string: "https://cdn.other.net/hop-5")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://cdn.other.net/hop-6"]
        )!
        final class OverflowBox: @unchecked Sendable { var request: URLRequest? }
        let overflowBox = OverflowBox()
        delegate.urlSession(
            session, task: task, willPerformHTTPRedirection: overflowResp,
            newRequest: request("https://cdn.other.net/hop-6", headers: sensitiveHeaders)
        ) { overflowBox.request = $0 }
        XCTAssertNil(overflowBox.request, "Exceeding redirect hop limit must be rejected")
    }
}
