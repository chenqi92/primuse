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
        for source in [MusicSourceType.aliyunDrive, .pan115, .pan123, .guangya, .drime] {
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
}
