import Testing
@testable import PrimuseKit

struct SidecarCoverProbeNamesTests {
    @Test("固定封面名试首字母大写、全大写和大写扩展名")
    func fixedNamesVaryCase() {
        let names = SidecarCoverProbeNames.names(for: ["cover", "folder"], varyingStemCase: true)
        #expect(names.first == "cover.jpg")
        #expect(names.contains("cover.JPG"))
        #expect(names.contains("Cover.jpg"))
        #expect(names.contains("COVER.JPG"))
        #expect(names.contains("Folder.jpg"))
        #expect(names.firstIndex(of: "cover.png")! < names.firstIndex(of: "folder.jpg")!)
        #expect(Set(names).count == names.count)
    }

    @Test("照原样写的名字只换扩展名的大小写")
    func writtenNamesKeepTheirCase() {
        let names = SidecarCoverProbeNames.names(for: ["藕断丝连.专辑"], varyingStemCase: false)
        #expect(names.prefix(2) == ["藕断丝连.专辑.jpg", "藕断丝连.专辑.JPG"])
        #expect(names.count == PrimuseConstants.supportedCoverExtensions.count * 2)
    }
}
