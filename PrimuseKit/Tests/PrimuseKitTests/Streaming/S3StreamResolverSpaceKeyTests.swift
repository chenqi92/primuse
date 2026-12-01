import Foundation
import Testing
@testable import PrimuseKit

@Test func s3StreamResolverPreservesLeadingAndTrailingSpacesInObjectKey() async throws {
    let song = Song(
        id: "s-space",
        title: "Intro",
        fileFormat: .flac,
        filePath: "/ Intro .flac ",
        sourceID: "src"
    )
    let source = MusicSource(
        name: "RustFS",
        type: .s3,
        host: "192.168.0.3",
        port: 19000,
        useSsl: false,
        username: "AKIA",
        basePath: " /music/ ",
        extraConfig: #"{"region":"us-east-1"}"#
    )
    let url = try await S3StreamResolver().streamURL(
        for: song,
        source: source,
        credential: SourceCredential(password: "secret")
    )
    #expect(url.absoluteString.hasPrefix("http://192.168.0.3:19000/music/%20Intro%20.flac%20?"))
}

@Test func s3ClockSkewPolicyLearnsOffsetOnlyFromClockOrSignatureErrors() {
    let sourceID = "s3-skew-test-\(UUID().uuidString)"
    defer { UserDefaults.standard.removeObject(forKey: "primuse.s3.clockOffset.\(sourceID)") }

    let local = Date(timeIntervalSince1970: 1_000)
    let accessDenied = Data("<?xml version=\"1.0\"?><Error><Code>AccessDenied</Code></Error>".utf8)
    #expect(
        S3ClockSkewPolicy.learnedOffset(
            statusCode: 403,
            serverDateHeader: "Thu, 01 Jan 1970 00:30:00 GMT",
            responseBody: accessDenied,
            for: sourceID,
            localDate: local
        ) == nil
    )

    let skewed = Data("<?xml version=\"1.0\"?><Error><Code>RequestTimeTooSkewed</Code></Error>".utf8)
    let learned = S3ClockSkewPolicy.learnedOffset(
        statusCode: 403,
        serverDateHeader: "Thu, 01 Jan 1970 00:30:00 GMT",
        responseBody: skewed,
        for: sourceID,
        localDate: local
    )
    #expect(learned == 800)
    #expect(S3ClockSkewPolicy.storedOffset(for: sourceID) == 800)
}
