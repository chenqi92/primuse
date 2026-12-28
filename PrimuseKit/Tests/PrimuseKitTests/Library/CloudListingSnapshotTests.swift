import CryptoKit
import Foundation
import Testing
@testable import PrimuseKit

struct CloudListingSnapshotTests {
    private func file(_ name: String, revision: String?) -> CloudListingSnapshot.File {
        .init(id: name, path: name, name: name, parent: "id", size: 8, modified: nil, revision: revision)
    }

    @Test func guangYaFolderChangesAndIncompletePages() throws {
        let data = Data(#"{"code":0,"data":{"total":2,"list":[{"fileId":"1","fileName":"dir","resType":2,"ctime":12,"utime":34},{"resType":1}]}}"#.utf8)
        let page = try #require(GuangYaAPIProtocol.parseFileList(data))
        #expect(page.entries.first?.updatedAt == Date(timeIntervalSince1970: 34))
        #expect(GuangYaAPIProtocol.parseFileList(data, requireComplete: true) == nil)
    }

    @Test func reusedOnlyWithCompleteVersionsAndUnchangedSidecars() throws {
        for source in [MusicSourceType.aliyunDrive, .pan115, .pan123, .guangya, .drime, .webdav, .infiniCloud, .openList] {
            var first = try #require(CloudListingSnapshot(source: source, baseline: nil, deep: false))
            let media = file("media", revision: "1")
            let image = file("cover.jpg", revision: "a")
            let firstMatch = first.unchanged("id", files: [media, image])
            #expect(!firstMatch)
            let state = SourceSyncState(sourceID: "s", scopeFingerprint: "scope", cursors: first.current,
                                        index: SourceSyncIndex(), scanEpoch: 1)
            var next = try #require(CloudListingSnapshot(source: source, baseline: state, deep: false))
            let unchanged = next.unchanged("id", files: [image, media])
            #expect(unchanged)
            let deleted = next.unchanged("id", files: [media])
            #expect(!deleted)
            let replaced = next.unchanged("id", files: [file("media", revision: "2"), image])
            #expect(!replaced)
            let sidecarChanged = next.unchanged("id", files: [media, file("cover.jpg", revision: "b")])
            #expect(!sidecarChanged)
            let moved = next.unchanged("moved", files: [media, image])
            #expect(!moved)
            let unversioned = next.unchanged("id", files: [file("media", revision: nil), image])
            #expect(!unversioned)
            var deep = try #require(CloudListingSnapshot(source: source, baseline: state, deep: true))
            let forced = deep.unchanged("id", files: [media, image])
            #expect(!forced)
        }
        #expect(CloudListingSnapshot(source: .oneDrive, baseline: nil, deep: false) == nil)
    }

    /// 旧版本留下的摘要只算文件列表。分轨表的解析规则改过,带 .cue 的文件夹再看一遍,别的照旧认得。
    @Test func foldersWithACueSheetAreLookedAtOnceMoreAfterTheParserChanged() throws {
        let album = [file("disc.wav", revision: "1"), file("Disc.CUE", revision: "2")]
        let plain = [file("song.flac", revision: "1"), file("cover.jpg", revision: "2")]
        func earlierCursor(_ directory: String, _ files: [CloudListingSnapshot.File]) throws -> (String, String) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var hash = SHA256()
            for file in files.sorted(by: { $0.path < $1.path }) { hash.update(data: try encoder.encode(file)) }
            let key = "listing.v1." + Data(SHA256.hash(data: Data(directory.utf8))).base64EncodedString()
            return (key, Data(hash.finalize()).base64EncodedString())
        }
        let earlier = try [earlierCursor("album", album), earlierCursor("plain", plain)]
        var state = SourceSyncState(sourceID: "s", scopeFingerprint: "scope", cursors: Dictionary(uniqueKeysWithValues: earlier),
                                    index: SourceSyncIndex(), scanEpoch: 1)
        var first = try #require(CloudListingSnapshot(source: .pan123, baseline: state, deep: false))
        let plainMatches = first.unchanged("plain", files: plain)
        #expect(plainMatches)
        let albumMatches = first.unchanged("album", files: album)
        #expect(!albumMatches)
        state.cursors = first.current
        var second = try #require(CloudListingSnapshot(source: .pan123, baseline: state, deep: false))
        let albumSettles = second.unchanged("album", files: album)
        #expect(albumSettles)
    }
}
