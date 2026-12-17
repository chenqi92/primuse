import Foundation
import Testing
@testable import PrimuseKit

/// 应答夹具照 OpenList v4 的 Go 结构写:`common.Resp`(code / message / data)、
/// `handles.FsListResp`、`handles.FsGetResp`(内嵌 `ObjResp`)、`handles.UserResp`(内嵌 `model.User`)。
@Suite("OpenList REST protocol")
struct OpenListAPIProtocolTests {
    // MARK: - 类型

    @Test func sourceTypeSitsNextToWebDAVAndBehavesLikeAnAddressSource() {
        let type = MusicSourceType.openList
        #expect(type.rawValue == "openList")
        #expect(type.displayName == "OpenList")
        #expect(type.category == .protocol)
        // OpenList 的图标授权不许商用，拿到许可前画符号。
        #expect(type.brandIconKey == nil)
        #expect(type.defaultPort == 5244)
        #expect(type.defaultPort(useSsl: false) == 5244 && type.defaultPort(useSsl: true) == 5245)
        #expect(type.requiresHost && type.requiresCredentials && type.supportsAnonymous && !type.requiresOAuth)
        #expect(type.supportsAdaptiveConnections && type.supportsEndpointSpecificPath && !type.endpointPathPrefixSelectsContent)
        #expect(type.usesHTTPTransport && type.supportsRangeStreaming && type.supportsEmbeddedMetadataBackfill)
        #expect(type.continuesToDirectorySelectionAfterCreation && type.supportsFolderRescan && type.supportsFileDeletion)
        #expect(!type.isServerLibrary && !type.scansEntireLibrary && !type.usesOpaqueDirectoryIdentifiers)
        #expect(type.itemPathsCarryFileNames && !type.supportsSidecarWriting)
        #expect(!type.usesPooledHTTPMetadataRangeReads)
        #expect(SourceServiceFingerprint.canConfirmIdentity(of: type))
        #expect(SourceServiceFingerprint.probeRequest(for: type)?.path == "/api/public/settings")
        #expect(PalveniConnectServiceKindPolicy.kinds(for: type).isSuperset(of: ["openlist", "alist", "http", "https"]))
        #expect(RangeStreamingPrefetchPolicy.aheadCount(for: type, defaultValue: 4) == 1)
        let protocols = MusicSourceType.groupedByCategory.first { $0.0 == .protocol }?.1 ?? []
        #expect(protocols.firstIndex(of: .openList) == protocols.firstIndex(of: .webdav).map { $0 + 1 })
    }

    @Test func fingerprintConfirmsOnlyTheSettingsEnvelope() {
        let settings = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200,
            bodyPrefix: #"{"code":200,"message":"success","data":{"allow_indexed":"false","allow_mounted":"true","announcement":""}}"#
        )
        #expect(SourceServiceFingerprint.evaluate(settings, sourceType: .openList) == .confirmed)
        let otherGinService = SourceServiceFingerprint.ProbeResponse(
            statusCode: 200, bodyPrefix: #"{"code":200,"message":"success","data":{"items":[]}}"#
        )
        #expect(SourceServiceFingerprint.evaluate(otherGinService, sourceType: .openList) == .responded(statusCode: 200))
        let html = SourceServiceFingerprint.ProbeResponse(statusCode: 200, bodyPrefix: "<!doctype html><title>OpenList</title>")
        #expect(SourceServiceFingerprint.evaluate(html, sourceType: .openList) == .responded(statusCode: 200))
    }

    // MARK: - 地址

    @Test func serverBaseURLKeepsTheReverseProxyPrefix() throws {
        let plain = try #require(OpenListAPIProtocol.serverBaseURL(host: "192.168.1.5", port: 5244, useSSL: false, basePath: nil))
        #expect(plain.absoluteString == "http://192.168.1.5:5244")
        let proxied = try #require(OpenListAPIProtocol.serverBaseURL(host: "pan.example.com", port: 443, useSSL: true, basePath: "/alist/"))
        #expect(proxied.absoluteString == "https://pan.example.com:443/alist")
        let typed = try #require(OpenListAPIProtocol.serverBaseURL(host: "https://pan.example.com/ol", port: nil, useSSL: false, basePath: "/ignored"))
        #expect(typed.absoluteString == "https://pan.example.com/ol")
        let ipv6 = try #require(OpenListAPIProtocol.serverBaseURL(host: "fd00::5", port: 5244, useSSL: false, basePath: nil))
        #expect(ipv6.host == "fd00::5" && ipv6.port == 5244)
        #expect(OpenListAPIProtocol.serverBaseURL(host: "", port: nil, useSSL: true, basePath: nil) == nil)
        #expect(OpenListAPIProtocol.serverBaseURL(host: "https://user:secret@pan.example.com", port: nil, useSSL: true, basePath: nil) == nil)
        #expect(OpenListAPIProtocol.serverBaseURL(host: "ftp://pan.example.com", port: nil, useSSL: false, basePath: nil) == nil)
        #expect(OpenListAPIProtocol.serverBaseURL(host: "pan.example.com", port: nil, useSSL: true, basePath: "/a/../b") == nil)

        let api = try #require(OpenListAPIProtocol.apiURL(baseURL: proxied, endpoint: "api/fs/list"))
        #expect(api.absoluteString == "https://pan.example.com:443/alist/api/fs/list")
        #expect(OpenListAPIProtocol.apiURL(baseURL: plain, endpoint: "/api/me")?.absoluteString == "http://192.168.1.5:5244/api/me")
    }

    @Test func pathsAreNormalizedAndNeverClimbOut() {
        #expect(OpenListAPIProtocol.normalizedPath("") == "/")
        #expect(OpenListAPIProtocol.normalizedPath("//Music///Album/") == "/Music/Album")
        #expect(OpenListAPIProtocol.normalizedPath("百度/歌") == "/百度/歌")
        #expect(OpenListAPIProtocol.normalizedPath("/a/../b") == nil)
        #expect(OpenListAPIProtocol.normalizedPath("/a/./b") == nil)
        #expect(OpenListAPIProtocol.normalizedPath("/a\nb") == nil)
        #expect(OpenListAPIProtocol.join("/", "a b.flac") == "/a b.flac")
        #expect(OpenListAPIProtocol.join("/Music/", "a.flac") == "/Music/a.flac")
        #expect(OpenListAPIProtocol.parentPath(of: "/Music/Album/a.flac") == "/Music/Album")
        #expect(OpenListAPIProtocol.parentPath(of: "/a.flac") == "/")
        #expect(OpenListAPIProtocol.lastComponent(of: "/Music/Album/a.flac") == "a.flac")
        #expect(OpenListAPIProtocol.selfAndAncestors(of: "/a/b/c") == ["/a/b/c", "/a/b", "/a", "/"])
        #expect(OpenListAPIProtocol.selfAndAncestors(of: "/") == ["/"])
    }

    @Test func pathSegmentsArePercentEncodedOneByOne() {
        #expect(OpenListAPIProtocol.encodedPath("/") == "/")
        #expect(OpenListAPIProtocol.encodedPath("/百度网盘/陈试声 - 某首歌.flac")
            == "/%E7%99%BE%E5%BA%A6%E7%BD%91%E7%9B%98/%E9%99%88%E8%AF%95%E5%A3%B0%20-%20%E6%9F%90%E9%A6%96%E6%AD%8C.flac")
        #expect(OpenListAPIProtocol.encodedPath("/a+b/c#d?e%f&g") == "/a%2Bb/c%23d%3Fe%25f%26g")
        #expect(OpenListAPIProtocol.encodedPath("/A-Z_a.z~0") == "/A-Z_a.z~0")
    }

    @Test func downloadLinkJoinsTheAccountRootAndCarriesTheSign() throws {
        let base = try #require(URL(string: "https://pan.example.com/alist"))
        let signed = try #require(OpenListAPIProtocol.downloadURL(
            baseURL: base, userBasePath: "/team", path: "/音乐/a b+c.flac", sign: "hmac:0="
        ))
        #expect(signed.absoluteString == "https://pan.example.com/alist/d/team/%E9%9F%B3%E4%B9%90/a%20b%2Bc.flac?sign=hmac%3A0%3D")
        let unsigned = try #require(OpenListAPIProtocol.downloadURL(
            baseURL: URL(string: "http://10.0.0.2:5244")!, userBasePath: "/", path: "/a.mp3", sign: ""
        ))
        #expect(unsigned.absoluteString == "http://10.0.0.2:5244/d/a.mp3")
        #expect(OpenListAPIProtocol.serverPath(userBasePath: "/team/", path: "/") == "/team")
        #expect(OpenListAPIProtocol.downloadURL(baseURL: base, userBasePath: nil, path: "/", sign: nil) == nil)
        #expect(OpenListAPIProtocol.downloadURL(baseURL: base, userBasePath: nil, path: "/../etc", sign: nil) == nil)
    }

    // MARK: - 请求体

    @Test func loginHashMatchesTheServerStaticHash() throws {
        #expect(OpenListAPIProtocol.passwordHash("123456") == "e166b45e39301021e897e3a6713e11171893217ad2901cf28c2c09c8d54e55d9")
        #expect(OpenListAPIProtocol.passwordHash("pässwörd") == "6e08fcd918e41e2bf8f654e3665993f1f1e856e8a55aa986d6820b8d4ebb63d7")
        let body = try json(OpenListAPIProtocol.loginBody(username: "admin", password: "123456", otpCode: " 123 456 "))
        #expect(body["username"] as? String == "admin")
        #expect(body["password"] as? String == "e166b45e39301021e897e3a6713e11171893217ad2901cf28c2c09c8d54e55d9")
        #expect(body["otp_code"] as? String == "123 456")
        let legacy = try json(OpenListAPIProtocol.loginBody(username: "admin", password: "123456", otpCode: nil, hashed: false))
        #expect(legacy["password"] as? String == "123456" && legacy["otp_code"] as? String == "")
    }

    @Test func listGetAndRemoveBodiesUseTheServerFieldNames() throws {
        let list = try json(OpenListAPIProtocol.listBody(path: "/a", password: nil, page: 2, perPage: 1000))
        #expect(list["path"] as? String == "/a" && list["password"] as? String == "")
        #expect(list["page"] as? Int == 2 && list["per_page"] as? Int == 1000 && list["refresh"] as? Bool == false)
        let get = try json(OpenListAPIProtocol.getBody(path: "/a/b.flac", password: "pw"))
        #expect(get["path"] as? String == "/a/b.flac" && get["password"] as? String == "pw")
        let remove = try json(OpenListAPIProtocol.removeBody(directory: "/a", names: ["b.flac"]))
        #expect(remove["dir"] as? String == "/a" && remove["names"] as? [String] == ["b.flac"])
    }

    // MARK: - 应答

    @Test func envelopeIsReadWhateverTheDataIs() {
        #expect(OpenListAPIProtocol.envelope(Data(#"{"code":403,"message":"password is incorrect or you have no permission","data":null}"#.utf8))
            == .init(code: 403, message: "password is incorrect or you have no permission"))
        #expect(OpenListAPIProtocol.envelope(Data(#"{"code":200,"message":"success","data":[{"name":"x"}]}"#.utf8))?.code == 200)
        #expect(OpenListAPIProtocol.envelope(Data(#"{"code":200,"message":"success","data":"text"}"#.utf8))?.code == 200)
        #expect(OpenListAPIProtocol.envelope(Data("<html>502 Bad Gateway</html>".utf8)) == nil)
    }

    @Test func listingWithNullContentIsAnEmptyFolder() throws {
        let listing = try #require(OpenListAPIProtocol.parseListing(Data(Self.emptyListing.utf8)))
        #expect(listing.objects.isEmpty && listing.total == 0 && listing.provider == "Local" && !listing.canWrite)
    }

    @Test func listingMapsObjectsDatesSignsAndProvider() throws {
        let listing = try #require(OpenListAPIProtocol.parseListing(Data(Self.albumListing.utf8)))
        #expect(listing.total == 4 && listing.provider == "BaiduNetdisk" && listing.canWrite)
        #expect(listing.objects.map(\.name) == ["CD1", "01 某首歌.flac", "cover.jpg"])
        let folder = listing.objects[0]
        #expect(folder.isDirectory && folder.sign == nil && folder.size == 0)
        let song = listing.objects[1]
        #expect(!song.isDirectory && song.size == 31_457_280 && song.type == OpenListObject.audioType)
        #expect(song.sign == "Qm9vbXRvd24=:0")
        #expect(song.hashInfo == #"{"md5":"0cc175b9c0f1b6a831c399e269772661"}"#)
        #expect(song.modifiedAt == Date(timeIntervalSince1970: 1_714_538_096))
        #expect(song.thumbnailURL == nil)
        // Go 的零时间表示不知道。
        #expect(listing.objects[2].modifiedAt == nil && listing.objects[2].hashInfo == nil)
    }

    @Test func dateParsingAcceptsGoRFC3339Variants() {
        let formatter = OpenListAPIProtocol.makeDateFormatter()
        let expected = Date(timeIntervalSince1970: 1_714_538_096)
        #expect(OpenListAPIProtocol.parseDate("2024-05-01T12:34:56+08:00", formatter: formatter) == expected)
        #expect(OpenListAPIProtocol.parseDate("2024-05-01T04:34:56.123456789Z", formatter: formatter) == expected)
        #expect(OpenListAPIProtocol.parseDate("2024-05-01T12:34:56.5+08:00", formatter: formatter) == expected)
        #expect(OpenListAPIProtocol.parseDate("0001-01-01T00:00:00Z", formatter: formatter) == nil)
        #expect(OpenListAPIProtocol.parseDate("", formatter: formatter) == nil)
        #expect(OpenListAPIProtocol.parseDate("yesterday", formatter: formatter) == nil)
    }

    @Test func fileInfoCarriesRawURLSignAndProvider() throws {
        let info = try #require(OpenListAPIProtocol.parseFile(Data(Self.fileInfo.utf8)))
        #expect(info.object.name == "01 某首歌.flac" && info.object.sign == "Qm9vbXRvd24=:0")
        #expect(info.rawURL?.host == "d.pcs.baidu.com")
        #expect(info.provider == "BaiduNetdisk")
        let failed = Data(#"{"code":500,"message":"object not found","data":null}"#.utf8)
        #expect(OpenListAPIProtocol.parseFile(failed) == nil)
    }

    @Test func meDistinguishesGuestsAndScopedRoots() throws {
        let admin = try #require(OpenListAPIProtocol.parseUser(Data(Self.me.utf8)))
        #expect(admin.username == "admin" && admin.basePath == "/team" && !admin.isGuest && admin.otpEnabled)
        let guest = try #require(OpenListAPIProtocol.parseUser(Data(Self.guestMe.utf8)))
        #expect(guest.isGuest && guest.basePath == "/" && !guest.isDisabled)
        #expect(OpenListAPIProtocol.parseToken(Data(#"{"code":200,"message":"success","data":{"token":"eyJ.abc.def"}}"#.utf8)) == "eyJ.abc.def")
        #expect(OpenListAPIProtocol.parseToken(Data(#"{"code":401,"message":"Invalid username or password","data":null}"#.utf8)) == nil)
    }

    @Test func publicSettingsIdentifyTheServer() throws {
        let info = try #require(OpenListAPIProtocol.parseServerInfo(Data(Self.publicSettings.utf8)))
        #expect(info.version == "v4.2.10" && info.siteTitle == "家里的 OpenList")
        #expect(OpenListAPIProtocol.parseServerInfo(Data(#"{"code":200,"message":"success","data":{"foo":"bar"}}"#.utf8)) == nil)
        #expect(OpenListAPIProtocol.parseServerInfo(Data("<html></html>".utf8)) == nil)
    }

    @Test func baiduLinksGetTheirUserAgent() {
        #expect(OpenListAPIProtocol.userAgent(forProvider: "BaiduNetdisk") == "pan.baidu.com")
        #expect(OpenListAPIProtocol.userAgent(forProvider: "BaiduPhoto") == "pan.baidu.com")
        #expect(OpenListAPIProtocol.userAgent(forProvider: "AliyundriveOpen") == nil)
        #expect(OpenListAPIProtocol.userAgent(forProvider: nil) == nil)
        #expect(OpenListAPIProtocol.userAgent(forMediaHost: "d.pcs.baidu.com") == "pan.baidu.com")
        #expect(OpenListAPIProtocol.userAgent(forMediaHost: "allall01.baidupcs.com") == "pan.baidu.com")
        #expect(OpenListAPIProtocol.userAgent(forMediaHost: "baidupcs.com.evil.example") == nil)
        #expect(OpenListAPIProtocol.userAgent(forMediaHost: "cdn.aliyundrive.net") == nil)
    }

    @Test func serverCodesMapToErrors() {
        #expect(OpenListServiceError.classify(code: 403, message: "password is incorrect or you have no permission", path: "/a")
            == .passwordRequired(path: "/a"))
        #expect(OpenListServiceError.classify(code: 500, message: "failed get objs: object not found", path: "/a") == .notFound(path: "/a"))
        #expect(OpenListServiceError.classify(code: 500, message: "storage error", path: "/a") == .server(code: 500, message: "storage error"))
        #expect(OpenListServiceError.classify(code: 402, message: "Invalid 2FA code", path: nil) == .twoFactorRequired)
        #expect(OpenListServiceError.classify(code: 429, message: "Too many", path: nil) == .tooManyAttempts)
        #expect(OpenListServiceError.passwordRequired(path: "/a").needsUserInput)
        #expect(!OpenListServiceError.notFound(path: "/a").needsUserInput)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - 夹具

    static let emptyListing = #"""
    {"code":200,"message":"success","data":{"content":null,"total":0,"readme":"","header":"","write":false,"write_content_bypass":false,"provider":"Local"}}
    """#

    static let albumListing = #"""
    {"code":200,"message":"success","data":{"content":[
      {"name":"CD1","size":0,"is_dir":true,"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"","thumb":"","type":1,"hashinfo":"null","hash_info":null},
      {"name":"01 某首歌.flac","size":31457280,"is_dir":false,"modified":"2024-05-01T12:34:56.000+08:00","created":"0001-01-01T00:00:00Z","sign":"Qm9vbXRvd24=:0","thumb":"","type":3,"hashinfo":"{\"md5\":\"0cc175b9c0f1b6a831c399e269772661\"}","hash_info":{"md5":"0cc175b9c0f1b6a831c399e269772661"}},
      {"name":"cover.jpg","size":20480,"is_dir":false,"modified":"0001-01-01T00:00:00Z","created":"0001-01-01T00:00:00Z","sign":"","thumb":"","type":5,"hashinfo":"{}","hash_info":{}},
      {"name":"../escape","size":1,"is_dir":false,"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"","thumb":"","type":0,"hashinfo":"null","hash_info":null}
    ],"total":4,"readme":"","header":"","write":true,"write_content_bypass":false,"provider":"BaiduNetdisk"}}
    """#

    static let fileInfo = #"""
    {"code":200,"message":"success","data":{"name":"01 某首歌.flac","size":31457280,"is_dir":false,"modified":"2024-05-01T12:34:56+08:00","created":"2024-05-01T12:34:56+08:00","sign":"Qm9vbXRvd24=:0","thumb":"","type":3,"hashinfo":"null","hash_info":null,"raw_url":"https://d.pcs.baidu.com/file/abc?fid=1&dstime=1714538096","readme":"","header":"","provider":"BaiduNetdisk","related":null}}
    """#

    static let me = #"""
    {"code":200,"message":"success","data":{"id":1,"username":"admin","password":"","base_path":"/team","role":2,"disabled":false,"permission":16383,"sso_id":"","allow_ldap":true,"otp":true}}
    """#

    static let guestMe = #"""
    {"code":200,"message":"success","data":{"id":2,"username":"guest","password":"","base_path":"/","role":1,"disabled":false,"permission":0,"sso_id":"","allow_ldap":true,"otp":false}}
    """#

    static let publicSettings = #"""
    {"code":200,"message":"success","data":{"allow_indexed":"false","allow_mounted":"true","announcement":"","audio_autoplay":"true","site_title":"家里的 OpenList","version":"v4.2.10"}}
    """#
}
