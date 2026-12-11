import CoreGraphics
import Foundation
import Testing
@testable import PrimuseKit

@Suite("来源品牌图标")
struct SourceBrandIconTests {
    /// 协议与本机来源没有厂商，界面继续画 SF Symbol；OpenList 的图标授权不许商用，拿到许可前也画符号。
    private static let symbolOnlyTypes: Set<MusicSourceType> = [
        .webdav, .smb, .ftp, .sftp, .nfs, .upnp, .s3, .appleMusic, .appleMusicLibrary, .local, .openList,
    ]

    @Test("有厂商的来源都有图标键，协议与本机来源没有")
    func everyVendorTypeHasAKey() {
        for type in MusicSourceType.allCases {
            if Self.symbolOnlyTypes.contains(type) {
                #expect(type.brandIconKey == nil, "\(type.rawValue)")
            } else {
                #expect(type.brandIconKey != nil, "\(type.rawValue)")
            }
        }
    }

    @Test("图标键互不相同，只用小写字母与数字（三个 App 共用同一套文件名）")
    func keysAreUniqueAndPlain() {
        let keys = MusicSourceType.allCases.compactMap(\.brandIconKey)
        #expect(Set(keys).count == keys.count)
        for key in keys {
            #expect(!key.isEmpty)
            #expect(key.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) }, "\(key)")
        }
        #expect(MusicSourceType.synologyAudioStation.brandIconKey == "synologyaudio")
        #expect(MusicSourceType.baiduPan.brandIconKey == "baidupan")
        #expect(SourceBrandIconCatalog.resourceName(forKey: "baidupan") == "brand-baidupan")
    }

    @Test("每个图标键在包里都有一张 256 px 的方图")
    func everyKeyIsBundledAndDecodes() throws {
        for type in MusicSourceType.allCases {
            guard let key = type.brandIconKey else { continue }
            #expect(SourceBrandIconCatalog.url(forKey: key) != nil, "brand-\(key).png")
            let image = try #require(SourceBrandIconCatalog.image(for: type), "\(key)")
            #expect(image.width == 256)
            #expect(image.height == 256)
        }
    }

    @Test("同一张图只解码一次，之后拿到的是同一个对象")
    func decodedImagesAreCached() throws {
        let first = try #require(SourceBrandIconCatalog.image(for: .baiduPan))
        let second = try #require(SourceBrandIconCatalog.image(for: .baiduPan))
        #expect(first === second)
    }

    @Test("没有图标的来源与包里缺的文件都回 nil，界面退回符号")
    func missingIconsFallBack() {
        #expect(SourceBrandIconCatalog.image(for: .webdav) == nil)
        #expect(SourceBrandIconCatalog.image(for: .local) == nil)
        #expect(SourceBrandIconCatalog.url(forKey: "no-such-vendor") == nil)
        #expect(SourceBrandIconCatalog.image(forKey: "no-such-vendor") == nil)
        // 第二次走缓存里记下的「没有」，结果不变。
        #expect(SourceBrandIconCatalog.image(forKey: "no-such-vendor") == nil)
        #expect(SourceBrandIconCatalog.decode(nil) == nil)
    }

    @Test("读不出图像的文件不会被当成图标")
    func undecodableFileYieldsNil() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceBrandIconTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("brand-broken.png")
        try Data("not a png".utf8).write(to: file)
        #expect(SourceBrandIconCatalog.decode(file) == nil)
    }
}
