import Foundation
import Testing
@testable import PrimuseKit

@Suite struct S3AddressingPolicyTests {
    @Test func otherS3ServicesKeepPathStyleAndTheirRegion() {
        let cases: [(endpoint: String, port: Int?, region: String?, host: String, path: String, signing: String)] = [
            ("s3.amazonaws.com", nil, "eu-west-1", "s3.amazonaws.com", "/music/a.flac", "eu-west-1"),
            ("s3.us-west-004.backblazeb2.com", nil, "us-west-004", "s3.us-west-004.backblazeb2.com", "/music/a.flac", "us-west-004"),
            ("acct.r2.cloudflarestorage.com", nil, "auto", "acct.r2.cloudflarestorage.com", "/music/a.flac", "auto"),
            ("192.168.0.3", 9000, nil, "192.168.0.3:9000", "/music/a.flac", "us-east-1"),
            ("minio.example.com/s3", nil, "", "minio.example.com", "/s3/music/a.flac", "us-east-1"),
            // 别的阿里云服务不是 OSS。
            ("ecs.aliyuncs.com", nil, "us-east-1", "ecs.aliyuncs.com", "/music/a.flac", "us-east-1"),
        ]
        for item in cases {
            let target = S3AddressingPolicy.target(
                endpoint: item.endpoint, port: item.port, scheme: "https", bucket: "music", configuredRegion: item.region
            )
            #expect(target.style == .path, "\(item.endpoint)")
            #expect(target.host == item.host, "\(item.endpoint)")
            #expect(target.canonicalURI(forKey: "/a.flac") == item.path, "\(item.endpoint)")
            #expect(target.region == item.signing, "\(item.endpoint)")
        }
    }

    @Test func aliyunOSSPutsTheBucketInTheHostAndSignsWithTheEndpointRegion() {
        let cases: [(endpoint: String, region: String?, host: String, signing: String)] = [
            ("oss-cn-hangzhou.aliyuncs.com", "us-east-1", "music.oss-cn-hangzhou.aliyuncs.com", "cn-hangzhou"),
            ("https://oss-cn-shanghai.aliyuncs.com/", nil, "music.oss-cn-shanghai.aliyuncs.com", "cn-shanghai"),
            ("oss-cn-beijing-internal.aliyuncs.com", "", "music.oss-cn-beijing-internal.aliyuncs.com", "cn-beijing"),
            ("s3.oss-cn-shenzhen.aliyuncs.com", "us-east-1", "music.s3.oss-cn-shenzhen.aliyuncs.com", "cn-shenzhen"),
            ("s3.oss-ap-southeast-1-internal.aliyuncs.com", nil, "music.s3.oss-ap-southeast-1-internal.aliyuncs.com", "ap-southeast-1"),
            ("cn-hangzhou.oss.aliyuncs.com", nil, "music.cn-hangzhou.oss.aliyuncs.com", "cn-hangzhou"),
            // 域名里的地域优先于填错的地域。
            ("oss-cn-hangzhou.aliyuncs.com", "cn-shanghai", "music.oss-cn-hangzhou.aliyuncs.com", "cn-hangzhou"),
            // 用户已经把桶写进了 endpoint。
            ("music.oss-cn-hangzhou.aliyuncs.com", nil, "music.oss-cn-hangzhou.aliyuncs.com", "cn-hangzhou"),
            // 传输加速域名看不出地域:照填的,`oss-` 前缀去掉。
            ("oss-accelerate.aliyuncs.com", "oss-cn-qingdao", "music.oss-accelerate.aliyuncs.com", "cn-qingdao"),
            ("oss-accelerate-overseas.aliyuncs.com", nil, "music.oss-accelerate-overseas.aliyuncs.com", "us-east-1"),
        ]
        for item in cases {
            let target = S3AddressingPolicy.target(
                endpoint: item.endpoint, port: nil, scheme: "https", bucket: "/music/", configuredRegion: item.region
            )
            #expect(target.style == .virtualHosted, "\(item.endpoint)")
            #expect(target.host == item.host, "\(item.endpoint)")
            #expect(target.region == item.signing, "\(item.endpoint)")
            #expect(target.canonicalURI(forKey: "") == "/", "\(item.endpoint)")
            #expect(target.canonicalURI(forKey: "/Albums/a b.flac") == "/Albums/a b.flac", "\(item.endpoint)")
        }
    }

    @Test func aliyunRegionNeedsAnOSSHost() {
        #expect(S3AddressingPolicy.aliyunRegion(fromHost: "oss-cn-hangzhou.aliyuncs.com:443") == "cn-hangzhou")
        #expect(S3AddressingPolicy.aliyunRegion(fromHost: "oss-music.oss-cn-chengdu.aliyuncs.com") == "cn-chengdu")
        #expect(S3AddressingPolicy.aliyunRegion(fromHost: "OSS-US-EAST-1.ALIYUNCS.COM") == "us-east-1")
        #expect(S3AddressingPolicy.aliyunRegion(fromHost: "oss.aliyuncs.com") == nil)
        #expect(S3AddressingPolicy.aliyunRegion(fromHost: "oss-cn-hangzhou.example.com") == nil)
        #expect(S3AddressingPolicy.aliyunRegion(fromHost: "[fd00::1]:9000") == nil)
        #expect(S3AddressingPolicy.style(forHost: "oss.aliyuncs.com") == .virtualHosted)
        #expect(S3AddressingPolicy.style(forHost: "aliyuncs.com") == .path)
    }

    @Test func playbackURLFollowsTheSameAddressing() async throws {
        let song = Song(id: "s", title: "A", fileFormat: .flac, filePath: "/Albums/a b.flac", sourceID: "src")
        let oss = MusicSource(
            name: "OSS", type: .s3, host: "oss-cn-hangzhou.aliyuncs.com", useSsl: true,
            username: "AK", basePath: "music", extraConfig: #"{"region":"us-east-1"}"#
        )
        let ossURL = try await S3StreamResolver().streamURL(for: song, source: oss, credential: SourceCredential(password: "secret"))
        #expect(ossURL.host == "music.oss-cn-hangzhou.aliyuncs.com")
        #expect(ossURL.path == "/Albums/a b.flac")
        let ossQuery = URLComponents(url: ossURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(ossQuery.first { $0.name == "X-Amz-Credential" }?.value?.contains("/cn-hangzhou/s3/aws4_request") == true)

        let minio = MusicSource(
            name: "MinIO", type: .s3, host: "minio.local", port: 9000, useSsl: false,
            username: "AK", basePath: "music", extraConfig: #"{"region":"home"}"#
        )
        let minioURL = try await S3StreamResolver().streamURL(for: song, source: minio, credential: SourceCredential(password: "secret"))
        #expect(minioURL.absoluteString.hasPrefix("http://minio.local:9000/music/Albums/a%20b.flac?"))
        let minioQuery = URLComponents(url: minioURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(minioQuery.first { $0.name == "X-Amz-Credential" }?.value?.contains("/home/s3/aws4_request") == true)
    }
}
