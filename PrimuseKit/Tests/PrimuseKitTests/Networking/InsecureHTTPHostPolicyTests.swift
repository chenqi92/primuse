import XCTest
@testable import PrimuseKit

final class InsecureHTTPHostPolicyTests: XCTestCase {
    func testNormalizesHostOnlyInputWithoutBroadeningScope() {
        XCTAssertEqual(InsecureHTTPHostPolicy.normalizedHost(" NAS.Example.com. "), "nas.example.com")
        XCTAssertEqual(InsecureHTTPHostPolicy.normalizedHost("http://nas.example.com:5000"), "nas.example.com")
        XCTAssertEqual(InsecureHTTPHostPolicy.normalizedHost("[fd00::1234]:5000"), "fd00::1234")
        XCTAssertNil(InsecureHTTPHostPolicy.normalizedHost("nas.example.com/path"))
    }

    func testRecognizesOnlyLocalAndPrivateAddressRanges() {
        for host in ["localhost", "diskstation.local", "nas.home", "nas.lan", "nas.internal", "10.0.0.8", "172.16.0.8", "172.31.255.8", "192.168.1.8", "169.254.2.3", "127.0.0.1", "::1", "fd00::8", "fe80::8"] {
            XCTAssertTrue(InsecureHTTPHostPolicy.isLocalNetworkHost(host), host)
        }
        for host in ["nas.example.com", "8.8.8.8", "172.15.0.8", "172.32.0.8", "2001:4860:4860::8888"] {
            XCTAssertFalse(InsecureHTTPHostPolicy.isLocalNetworkHost(host), host)
        }
    }

    func testCanonicalEndpointIncludesSchemeAndEffectivePort() throws {
        XCTAssertEqual(
            try XCTUnwrap(NetworkEndpointIdentity(rawValue: "HTTPS://NAS.Example.com/music")).key,
            "https://nas.example.com:443"
        )
        XCTAssertEqual(
            try XCTUnwrap(NetworkEndpointIdentity(rawValue: "http://nas.example.com:5000/music")).key,
            "http://nas.example.com:5000"
        )
        XCTAssertEqual(
            try XCTUnwrap(NetworkEndpointIdentity(rawValue: "https://[fd00::1234]:8443/music")).key,
            "https://[fd00::1234]:8443"
        )
    }

    func testEndpointTrustIdentitySeparatesSchemeAndPort() throws {
        let http = try XCTUnwrap(NetworkEndpointIdentity(rawValue: "http://nas.example.com:5000"))
        let https = try XCTUnwrap(NetworkEndpointIdentity(rawValue: "https://nas.example.com:5000"))
        let otherPort = try XCTUnwrap(NetworkEndpointIdentity(rawValue: "http://nas.example.com:5001"))

        XCTAssertNotEqual(http, https)
        XCTAssertNotEqual(http, otherPort)
    }

    func testRedirectSecurityPreservesEndpointOrConventionalUpgrade() {
        XCTAssertTrue(HTTPRedirectSecurityPolicy.allows(
            from: URL(string: "https://music.example.com:8443/api")!,
            to: URL(string: "https://music.example.com:8443/login")!
        ))
        XCTAssertTrue(HTTPRedirectSecurityPolicy.allows(
            from: URL(string: "http://music.example.com/api")!,
            to: URL(string: "https://music.example.com/login")!
        ))
        XCTAssertFalse(HTTPRedirectSecurityPolicy.allows(
            from: URL(string: "https://music.example.com/api")!,
            to: URL(string: "http://music.example.com/login")!
        ))
        XCTAssertFalse(HTTPRedirectSecurityPolicy.allows(
            from: URL(string: "https://music.example.com:8443/api")!,
            to: URL(string: "https://music.example.com:9443/login")!
        ))
        XCTAssertFalse(HTTPRedirectSecurityPolicy.allows(
            from: URL(string: "https://music.example.com/api")!,
            to: URL(string: "https://other.example.com/login")!
        ))
    }

    func testRedirectRequestFollowsOnlyAnActualSafeServerRedirect() throws {
        var directRequest = URLRequest(
            url: try XCTUnwrap(URL(string: "http://music.example.com:5000/api/login"))
        )
        directRequest.httpMethod = "POST"
        directRequest.httpBody = Data("credentials".utf8)
        directRequest.setValue("text/plain", forHTTPHeaderField: "Content-Type")

        let sameEndpointResponse = try XCTUnwrap(HTTPURLResponse(
            url: directRequest.url!,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/api/v2/login"]
        ))
        let sameEndpoint = try XCTUnwrap(HTTPRedirectRequestPolicy.redirectedRequest(
            from: directRequest,
            response: sameEndpointResponse
        ))
        XCTAssertEqual(sameEndpoint.url?.absoluteString, "http://music.example.com:5000/api/v2/login")
        XCTAssertEqual(sameEndpoint.httpMethod, "POST")
        XCTAssertEqual(sameEndpoint.httpBody, directRequest.httpBody)

        let upgradeRequest = URLRequest(
            url: try XCTUnwrap(URL(string: "http://music.example.com/catalog"))
        )
        let upgradeResponse = try XCTUnwrap(HTTPURLResponse(
            url: upgradeRequest.url!,
            statusCode: 301,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://music.example.com/catalog"]
        ))
        XCTAssertEqual(
            HTTPRedirectRequestPolicy.redirectedRequest(
                from: upgradeRequest,
                response: upgradeResponse
            )?.url?.absoluteString,
            "https://music.example.com/catalog"
        )

        let ordinaryHTTPResponse = try XCTUnwrap(HTTPURLResponse(
            url: upgradeRequest.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://music.example.com/catalog"]
        ))
        XCTAssertNil(HTTPRedirectRequestPolicy.redirectedRequest(
            from: upgradeRequest,
            response: ordinaryHTTPResponse
        ))

        let unsafeResponse = try XCTUnwrap(HTTPURLResponse(
            url: directRequest.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://music.example.com:5001/api/login"]
        ))
        XCTAssertNil(HTTPRedirectRequestPolicy.redirectedRequest(
            from: directRequest,
            response: unsafeResponse
        ))
    }

    func testRedirectRequestMatchesURLSessionMethodSemantics() throws {
        var request = URLRequest(
            url: try XCTUnwrap(URL(string: "http://music.example.com/submit"))
        )
        request.httpMethod = "POST"
        request.httpBody = Data("payload".utf8)
        request.setValue("7", forHTTPHeaderField: "Content-Length")
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")

        let response = try XCTUnwrap(HTTPURLResponse(
            url: request.url!,
            statusCode: 303,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/result"]
        ))
        let redirected = try XCTUnwrap(HTTPRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: response
        ))
        XCTAssertEqual(redirected.httpMethod, "GET")
        XCTAssertNil(redirected.httpBody)
        XCTAssertNil(redirected.value(forHTTPHeaderField: "Content-Length"))
        XCTAssertNil(redirected.value(forHTTPHeaderField: "Content-Type"))
    }

    func testMediaRedirectStripsCredentialsButPreservesRange() throws {
        var request = URLRequest(
            url: try XCTUnwrap(URL(string: "http://192.168.0.2:5244/dav/song.mp3"))
        )
        request.httpMethod = "GET"
        request.setValue("Basic secret", forHTTPHeaderField: "Authorization")
        request.setValue("session=secret", forHTTPHeaderField: "Cookie")
        let accessCode = FnMusicAPIProtocol.accessCodeHeaders("4321")
        for (name, value) in accessCode { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("bytes=0-262143", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 30

        let response = try XCTUnwrap(HTTPURLResponse(
            url: request.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "http://cdn.example.net/signed/song.mp3?token=opaque"]
        ))
        let redirected = try XCTUnwrap(HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: response
        ))

        XCTAssertEqual(redirected.url?.scheme, "https")
        XCTAssertEqual(redirected.url?.host, "cdn.example.net")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Range"), "bytes=0-262143")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(redirected.value(forHTTPHeaderField: "Cookie"))
        XCTAssertFalse(accessCode.isEmpty)
        for name in accessCode.keys { XCTAssertNil(redirected.value(forHTTPHeaderField: name), name) }
        XCTAssertEqual(
            redirected.timeoutInterval,
            HTTPMediaRedirectRetryPolicy.requestTimeout
        )
    }

    func testMediaRedirectUpgradesPublicHTTPCDNFromHTTPSOrigin() throws {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://dav.example.com/song.mp3")))
        request.httpMethod = "GET"
        request.setValue("Basic secret", forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        let response = try XCTUnwrap(HTTPURLResponse(
            url: request.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "http://cdn.example.net/signed/song.mp3?token=opaque"]
        ))

        let redirected = try XCTUnwrap(HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: response
        ))

        XCTAssertEqual(redirected.url?.scheme, "https")
        XCTAssertEqual(redirected.url?.host, "cdn.example.net")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Range"), "bytes=0-4095")
        XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
    }

    func testMediaRedirectRejectsWritesAndHTTPSDowngrades() throws {
        var post = URLRequest(url: try XCTUnwrap(URL(string: "https://dav.example.com/song.mp3")))
        post.httpMethod = "POST"
        let crossHost = try XCTUnwrap(HTTPURLResponse(
            url: post.url!,
            statusCode: 307,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://cdn.example.net/song.mp3"]
        ))
        XCTAssertNil(HTTPMediaRedirectRequestPolicy.redirectedRequest(from: post, response: crossHost))

        var get = post
        get.httpMethod = "GET"
        let downgrade = try XCTUnwrap(HTTPURLResponse(
            url: get.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "http://192.168.0.2/song.mp3"]
        ))
        XCTAssertNil(HTTPMediaRedirectRequestPolicy.redirectedRequest(from: get, response: downgrade))
    }

    func testMediaRedirectRetryPolicyOnlyRetriesTransientFailures() {
        XCTAssertTrue(HTTPMediaRedirectRetryPolicy.isRetryable(statusCode: 403))
        XCTAssertTrue(HTTPMediaRedirectRetryPolicy.isRetryable(statusCode: 429))
        XCTAssertTrue(HTTPMediaRedirectRetryPolicy.isRetryable(statusCode: 503))
        XCTAssertFalse(HTTPMediaRedirectRetryPolicy.isRetryable(statusCode: 206))
        XCTAssertTrue(HTTPMediaRedirectRetryPolicy.isRetryable(error: URLError(.timedOut)))
        XCTAssertTrue(HTTPMediaRedirectRetryPolicy.isRetryable(error: URLError(.networkConnectionLost)))
        XCTAssertFalse(HTTPMediaRedirectRetryPolicy.isRetryable(error: URLError(.cancelled)))
        XCTAssertFalse(HTTPMediaRedirectRetryPolicy.isRetryable(error: URLError(.secureConnectionFailed)))
    }

    /// 只有转过去的那台主机没给成才重新要直链,而且只要一次;除了交出去的那份,落下来的内容都要收拾掉。
    func testMediaRedirectFollowerAsksForOneFreshLinkOnlyAfterTheOutsideHostFailed() async throws {
        /// 状态 0 表示没有回应。`own` 是原来那台服务器的回答,`outside` 是转过去那台每次的回答,不够时重复最后一个。
        final class Script: @unchecked Sendable {
            let own: Int, outside: [Int], headers: [String: String]
            var asked = 0, loads = 0, discarded = 0
            init(own: Int = 302, outside: [Int] = [206], headers: [String: String] = [:]) {
                self.own = own
                self.outside = outside
                self.headers = headers
            }
            func answer(_ request: URLRequest) throws -> (Int, URLResponse) {
                let isOwn = request.url?.host == "music.example.com"
                if isOwn { asked += 1 }
                let status = isOwn ? own : outside[min(asked, outside.count) - 1]
                guard status > 0 else { throw URLError(.timedOut) }
                loads += 1
                return (loads, HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: isOwn ? ["Location": "https://cdn.example.net/signed"] : headers
                )!)
            }
        }
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://music.example.com/song.flac")))
        func check(_ script: Script, asked: Int, status: Int?, line: UInt = #line) async {
            let result = try? await HTTPMediaRedirectFollower.response(
                for: request, discard: { _ in script.discarded += 1 }
            ) { try script.answer($0) }
            XCTAssertEqual(script.asked, asked, line: line)
            XCTAssertEqual((result?.1 as? HTTPURLResponse)?.statusCode, status, line: line)
            XCTAssertEqual(script.loads - script.discarded, status == nil ? 0 : 1, line: line)
        }

        await check(Script(), asked: 1, status: 206)
        await check(Script(outside: [403, 206]), asked: 2, status: 206)
        await check(Script(outside: [403, 403]), asked: 2, status: 403)
        await check(Script(outside: [0, 206]), asked: 2, status: 206)
        await check(Script(outside: [0, 0]), asked: 2, status: nil)
        await check(Script(outside: [429]), asked: 1, status: 429)
        await check(Script(outside: [503], headers: ["Retry-After": "30"]), asked: 1, status: 503)
        await check(Script(outside: [302], headers: ["Location": "/again"]), asked: 1, status: nil)
        await check(Script(own: 403), asked: 1, status: 403)
        await check(Script(own: 0), asked: 1, status: nil)

        let stopped = Script(outside: [206])
        let task = Task {
            try await HTTPMediaRedirectFollower.response(for: request) {
                withUnsafeCurrentTask { $0?.cancel() }
                return try stopped.answer($0)
            }
        }
        _ = await task.result
        XCTAssertEqual(stopped.loads, 1)
    }

    func testRequiresTrustOnlyForPublicCleartextHTTP() throws {
        XCTAssertTrue(InsecureHTTPHostPolicy.requiresExplicitTrust(for: try XCTUnwrap(URL(string: "http://nas.example.com:5000"))))
        XCTAssertTrue(InsecureHTTPHostPolicy.requiresExplicitTrust(for: try XCTUnwrap(URL(string: "http://8.8.8.8:5000"))))
        XCTAssertFalse(InsecureHTTPHostPolicy.requiresExplicitTrust(for: try XCTUnwrap(URL(string: "http://192.168.1.8:5000"))))
        XCTAssertFalse(InsecureHTTPHostPolicy.requiresExplicitTrust(for: try XCTUnwrap(URL(string: "https://nas.example.com:5001"))))
    }

    func testTrustMatchIsExact() {
        XCTAssertTrue(InsecureHTTPHostPolicy.matchesExactly(host: "NAS.EXAMPLE.COM", trustedHost: "nas.example.com"))
        XCTAssertFalse(InsecureHTTPHostPolicy.matchesExactly(host: "child.nas.example.com", trustedHost: "nas.example.com"))
        XCTAssertFalse(InsecureHTTPHostPolicy.matchesExactly(host: "evil-nas.example.com", trustedHost: "nas.example.com"))
    }
}
