import Testing
@testable import PrimuseKit

@Suite("Cloud drive add and edit flow")
struct CloudDriveSourceFlowPolicyTests {
    @Test("The ten OAuth and token drives go straight to the connection page")
    func connectionPageTypes() {
        let expected: Set<MusicSourceType> = [
            .baiduPan, .aliyunDrive, .googleDrive, .oneDrive, .dropbox,
            .drime, .pan115, .pan123, .guangya, .pcloud,
        ]
        let actual = Set(MusicSourceType.allCases.filter(CloudDriveSourceFlowPolicy.usesConnectionPage(for:)))
        #expect(actual == expected)
        #expect(!CloudDriveSourceFlowPolicy.usesConnectionPage(for: .infiniCloud))
        #expect(!CloudDriveSourceFlowPolicy.usesConnectionPage(for: .webdav))
    }

    @Test("A free service name is used as is")
    func defaultNameWithoutClash() {
        #expect(CloudDriveSourceFlowPolicy.defaultName(base: "百度网盘", existingNames: []) == "百度网盘")
        #expect(CloudDriveSourceFlowPolicy.defaultName(
            base: "百度网盘",
            existingNames: ["家里的百度", "Google Drive"]
        ) == "百度网盘")
    }

    @Test("A taken name gets the first free number")
    func defaultNameNumbersClashes() {
        #expect(CloudDriveSourceFlowPolicy.defaultName(base: "百度网盘", existingNames: ["百度网盘"]) == "百度网盘 2")
        #expect(CloudDriveSourceFlowPolicy.defaultName(
            base: "百度网盘",
            existingNames: ["百度网盘", "百度网盘 2"]
        ) == "百度网盘 3")
        #expect(CloudDriveSourceFlowPolicy.defaultName(
            base: "百度网盘",
            existingNames: ["百度网盘", "百度网盘 3"]
        ) == "百度网盘 2")
        #expect(CloudDriveSourceFlowPolicy.defaultName(
            base: "百度网盘",
            existingNames: ["百度网盘 2"]
        ) == "百度网盘")
    }

    @Test("Names compare without case and surrounding spaces, across all types")
    func defaultNameComparison() {
        #expect(CloudDriveSourceFlowPolicy.defaultName(
            base: "Google Drive",
            existingNames: ["  google drive "]
        ) == "Google Drive 2")
        #expect(CloudDriveSourceFlowPolicy.defaultName(
            base: "Dropbox",
            existingNames: ["DROPBOX", "dropbox 2 "]
        ) == "Dropbox 3")
    }

    @Test("A new cloud source is the same record the form used to save, connecting automatically")
    func draftSourceFields() {
        let baidu = CloudDriveSourceFlowPolicy.draftSource(type: .baiduPan, id: "draft-1", name: "百度网盘 2")
        #expect(baidu.id == "draft-1")
        #expect(baidu.name == "百度网盘 2")
        #expect(baidu.type == .baiduPan)
        #expect(baidu.autoConnect)
        #expect(baidu.authType == .oauth)
        #expect(baidu.useSsl == MusicSourceType.baiduPan.defaultSSL)
        #expect(baidu.port == MusicSourceType.baiduPan.defaultPort(useSsl: MusicSourceType.baiduPan.defaultSSL))
        #expect(baidu.host == nil && baidu.username == nil && baidu.basePath == nil)
        #expect(baidu.extraConfig == nil && baidu.scannedDirectories.isEmpty)
        #expect(baidu.cloudAccountID == nil && baidu.googleDriveAccessMode == nil)
        #expect(baidu.isEnabled && !baidu.isDeleted && !baidu.rememberDevice)

        #expect(CloudDriveSourceFlowPolicy.draftSource(type: .drime, name: "Drime").authType == .apiKey)
        let first = CloudDriveSourceFlowPolicy.draftSource(type: .pcloud, name: "pCloud")
        let second = CloudDriveSourceFlowPolicy.draftSource(type: .pcloud, name: "pCloud")
        #expect(first.id != second.id)
    }

    @Test("Sign-in state only claims what the Keychain shows")
    func signInState() {
        #expect(CloudDriveSourceFlowPolicy.signInState(tokensPresent: nil, accountEmail: "a@example.com") == nil)
        #expect(CloudDriveSourceFlowPolicy.signInState(tokensPresent: false, accountEmail: nil) == .signedOut)
        #expect(CloudDriveSourceFlowPolicy.signInState(tokensPresent: true, accountEmail: nil) == .signedIn(account: nil))
        #expect(CloudDriveSourceFlowPolicy.signInState(tokensPresent: true, accountEmail: "  ") == .signedIn(account: nil))
        #expect(CloudDriveSourceFlowPolicy.signInState(
            tokensPresent: true,
            accountEmail: " a@example.com "
        ) == .signedIn(account: "a@example.com"))
    }

    @Test("The header line drops the type name when the source is named after it")
    func headerDetail() {
        #expect(CloudDriveSourceFlowPolicy.headerDetail(
            sourceName: "百度网盘", typeName: "百度网盘", statusText: "已登录"
        ) == "已登录")
        #expect(CloudDriveSourceFlowPolicy.headerDetail(
            sourceName: "家里的百度", typeName: "百度网盘", statusText: "已登录"
        ) == "百度网盘 · 已登录")
        #expect(CloudDriveSourceFlowPolicy.headerDetail(
            sourceName: "家里的百度", typeName: "百度网盘", statusText: nil
        ) == "百度网盘")
        #expect(CloudDriveSourceFlowPolicy.headerDetail(
            sourceName: " google drive", typeName: "Google Drive", statusText: nil
        ).isEmpty)
    }
}
