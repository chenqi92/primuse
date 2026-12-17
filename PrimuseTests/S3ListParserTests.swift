import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

final class S3ListParserTests: XCTestCase {
    func testIndentedBackblazeListingKeepsExactKeysPrefixesAndFractionalTimestamps() throws {
        let page = try S3ListBucketResultParser.parse(data: Data("""
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <Name>music</Name>
            <Prefix></Prefix>
            <MaxKeys>1000</MaxKeys>
            <Delimiter>/</Delimiter>
            <IsTruncated>false</IsTruncated>
            <Contents>
                <ETag>"85f30635602dc09bd85957a6e82a2c21"</ETag>
                <Key>song.mp3</Key>
                <LastModified>2026-10-01T10:00:00.000Z</LastModified>
                <Size>1234</Size>
                <StorageClass>STANDARD</StorageClass>
            </Contents>
            <Contents>
                <ETag>"d41d8cd98f00b204e9800998ecf8427e"</ETag>
                <Key>EmptyFolder/</Key>
                <LastModified>2026-10-01T10:00:00.554Z</LastModified>
                <Size>0</Size>
            </Contents>
            <CommonPrefixes>
                <Prefix>2 mock Crew/</Prefix>
            </CommonPrefixes>
        </ListBucketResult>
        """.utf8), prefix: "")

        XCTAssertEqual(page.entries.count, 2)
        let file = try XCTUnwrap(page.entries.first { !$0.isDirectory })
        XCTAssertEqual(file.path, "song.mp3")
        XCTAssertEqual(file.name, "song.mp3")
        XCTAssertEqual(file.size, 1234)
        XCTAssertNotNil(file.modifiedDate)
        XCTAssertEqual(file.revision, "\"85f30635602dc09bd85957a6e82a2c21\"")
        let folder = try XCTUnwrap(page.entries.first { $0.isDirectory })
        XCTAssertEqual(folder.path, "2 mock Crew/")
        XCTAssertEqual(folder.name, "2 mock Crew")
        XCTAssertFalse(page.isTruncated)
    }

    func testCompactListingKeepsSpacesEntitiesAndContinuationToken() throws {
        let xml = #"<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">"#
            + "<IsTruncated>true</IsTruncated><NextContinuationToken>1ueGcxLPRx1Tr</NextContinuationToken>"
            + "<Contents><Key>Rock &amp; Roll/ Intro .flac</Key><Size>7</Size></Contents>"
            + "<CommonPrefixes><Prefix>Live &amp; Loud/</Prefix></CommonPrefixes>"
            + "</ListBucketResult>"
        let page = try S3ListBucketResultParser.parse(data: Data(xml.utf8), prefix: "")

        XCTAssertEqual(page.entries.map(\.path), ["Rock & Roll/ Intro .flac", "Live & Loud/"])
        XCTAssertEqual(page.entries.first?.name, " Intro .flac")
        XCTAssertTrue(page.isTruncated)
        XCTAssertEqual(page.nextContinuationToken, "1ueGcxLPRx1Tr")
    }

    /// B2 上 `... -The Sample + Paperfold/` 每次都 403：线上发的是原样 `+`，服务端读成空格，
    /// 和按 `%2B` 算的签名对不上。签名用的查询串必须和服务端按表单规则解出来的一致。
    func testListRequestSignsTheSameQueryTheServerDecodes() throws {
        let prefix = "Testora/1. Studio/1998 - Glass Lantern -The Sample + Paperfold/"
        let token = "1ueGcxLPRx1Tr+Ab/Cd=="
        let url = try XCTUnwrap(S3Source.listObjectsURL(
            bucketURL: try XCTUnwrap(URL(string: "https://s3.us-west-004.backblazeb2.com/music")),
            prefix: prefix,
            continuationToken: token
        ))
        let wireQuery = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .percentEncodedQuery)
        XCTAssertFalse(wireQuery.contains("+"))

        var serverDecoded: [String: String] = [:]
        for pair in wireQuery.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            serverDecoded[parts[0]] = parts.count > 1 ? parts[1] : ""
        }
        XCTAssertEqual(serverDecoded["prefix"], prefix)
        XCTAssertEqual(serverDecoded["continuation-token"], token)
        XCTAssertEqual(serverDecoded["delimiter"], "/")

        let canonical = S3Source.canonicalQueryString(for: url)
        XCTAssertTrue(canonical.contains("prefix=Testora%2F1.%20Studio%2F1998%20-%20Glass%20Lantern%20-The%20Sample%20%2B%20Paperfold%2F"))
        XCTAssertTrue(canonical.contains("continuation-token=1ueGcxLPRx1Tr%2BAb%2FCd%3D%3D"))
    }

    /// 阿里云 OSS 只认 virtual-hosted:桶放进域名,列目录、读文件都一样;其他 S3 兼容服务照旧 path-style。
    func testAliyunOSSUsesVirtualHostedURLsAndOtherServicesStayPathStyle() async throws {
        func source(_ endpoint: String, port: Int? = nil, bucket: String = "music") -> S3Source {
            S3Source(sourceID: "s3-addressing-" + UUID().uuidString, endpoint: endpoint, port: port, region: "us-east-1",
                     bucket: bucket, accessKey: "AK", secretKey: "secret", useSsl: true)
        }
        let oss = source("oss-cn-hangzhou.aliyuncs.com")
        let ossBucket = try await oss.bucketURL()
        let list = try XCTUnwrap(S3Source.listObjectsURL(bucketURL: ossBucket, prefix: "", continuationToken: nil))
        XCTAssertTrue(list.absoluteString.hasPrefix("https://music.oss-cn-hangzhou.aliyuncs.com/?"), list.absoluteString)
        let object = try await oss.objectURL(for: "/Albums/a b.flac")
        XCTAssertEqual(object.absoluteString, "https://music.oss-cn-hangzhou.aliyuncs.com/Albums/a%20b.flac")
        let alreadyInHost = try await source("music.oss-cn-hangzhou-internal.aliyuncs.com").objectURL(for: "a.flac")
        XCTAssertEqual(alreadyInHost.absoluteString, "https://music.oss-cn-hangzhou-internal.aliyuncs.com/a.flac")

        let b2 = try await source("s3.us-west-004.backblazeb2.com").objectURL(for: "/Albums/a b.flac")
        XCTAssertEqual(b2.absoluteString, "https://s3.us-west-004.backblazeb2.com/music/Albums/a%20b.flac")
        let minio = try await source("minio.local", port: 9000).bucketURL()
        XCTAssertEqual(minio.absoluteString, "https://minio.local:9000/music")
    }

    /// 401/403 只在错误码说的是凭据(或没有错误码)时才报「凭据被拒」,否则把错误码写进错误描述。
    func testListRejectionNamesTheServerErrorCodeUnlessItIsAboutCredentials() {
        func body(_ code: String) -> Data {
            Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>\(code)</Code><Message>m</Message></Error>".utf8)
        }
        let domain = S3Source.accessRejection(status: 403, body: body("SecondLevelDomainForbidden"))
        guard case SourceError.connectionFailed(let detail)? = domain as? SourceError else {
            return XCTFail("Expected a described failure, got \(domain)")
        }
        XCTAssertEqual(detail, "S3 HTTP 403 SecondLevelDomainForbidden")
        for credentialBody in [body("SignatureDoesNotMatch"), body("InvalidAccessKeyId"), body("AccessDenied"), Data()] {
            guard case SourceError.authenticationFailed? = S3Source.accessRejection(status: 403, body: credentialBody) as? SourceError else {
                return XCTFail("Credential rejections keep their meaning")
            }
        }
    }

    /// 桶根列得出来、某个前缀回 403 `AccessDenied`:是访问策略不让列这个文件夹,扫描跳过它;密钥、签名不对照旧是凭据被拒。
    func testAccessDeniedOnOnePrefixIsAFolderTheScanSkips() {
        func body(_ code: String) -> Data {
            Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>\(code)</Code><Message>m</Message></Error>".utf8)
        }
        let denied = S3Source.accessRejection(status: 403, body: body("AccessDenied"), prefix: "Music/Private/")
        guard let unreadable = denied as? RemoteLocationUnreadableError else {
            return XCTFail("Expected a folder the scan skips, got \(denied)")
        }
        XCTAssertEqual(unreadable.reason, .accessDenied)
        XCTAssertEqual(unreadable.path, "Music/Private/")
        for (status, rejected) in [(403, body("SignatureDoesNotMatch")), (401, body("AccessDenied")), (403, Data())] {
            guard case SourceError.authenticationFailed? = S3Source.accessRejection(status: status, body: rejected, prefix: "Music/") as? SourceError else {
                return XCTFail("Credential rejections on a prefix keep their meaning")
            }
        }
    }
}

