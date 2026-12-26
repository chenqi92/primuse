import Foundation
import Testing
@testable import PrimuseKit

@Suite("Network endpoint identity presigned redirect policy")
struct NetworkEndpointIdentityTests {
    @Test("Detects presigned query credentials case-insensitively")
    func detectsPresignedQueryCredentials() throws {
        let s3URL = try #require(URL(string: "https://nas.example.com/bucket/01.flac?X-Amz-Signature=deadbeef"))
        let ossURL = try #require(URL(string: "https://nas.example.com/bucket/01.flac?OSSAccessKeyId=ak&Expires=123"))
        let plainURL = try #require(URL(string: "https://nas.example.com/dav/01.flac?download=1"))

        #expect(HTTPMediaRedirectRequestPolicy.containsPresignedQueryCredentials(in: s3URL))
        #expect(HTTPMediaRedirectRequestPolicy.containsPresignedQueryCredentials(in: ossURL))
        #expect(!HTTPMediaRedirectRequestPolicy.containsPresignedQueryCredentials(in: plainURL))
    }

    @Test("Same-origin presigned redirects strip Authorization while keeping non-presigned same-origin auth")
    func stripsAuthorizationOnlyOnPresignedSameOriginRedirect() throws {
        let origin = try #require(URL(string: "https://nas.example.com/dav/01.flac"))
        var request = URLRequest(url: origin)
        request.httpMethod = "GET"
        request.setValue("Basic c2VjcmV0", forHTTPHeaderField: "Authorization")

        let presignedResponse = try #require(HTTPURLResponse(
            url: origin,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/minio/music/01.flac?X-Amz-Credential=ak&X-Amz-Signature=deadbeef"]
        ))
        let stripped = try #require(HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: presignedResponse
        ))
        #expect(stripped.value(forHTTPHeaderField: "Authorization") == nil)

        let plainResponse = try #require(HTTPURLResponse(
            url: origin,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "/dav/canonical/01.flac"]
        ))
        let kept = try #require(HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: request,
            response: plainResponse
        ))
        #expect(kept.value(forHTTPHeaderField: "Authorization") == "Basic c2VjcmV0")
    }
}
