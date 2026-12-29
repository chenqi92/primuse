import Foundation
import Testing
@testable import PrimuseKit

@Suite("新增音乐源分类折叠与检索策略")
struct SourceCatalogPresentationPolicyTests {
    @Test("远端四个分类默认展开，且完整覆盖全部非本机、非 Apple 的可选来源")
    func collapsibleGroupsCoverAllRemoteCatalogTypesAndDefaultExpanded() {
        let groups = SourceCatalogPresentationPolicy.collapsibleGroups()
        #expect(groups.map(\.category) == [.mediaServer, .nas, .protocol, .cloudDrive])

        let initial = SourceCatalogPresentationPolicy.initiallyExpandedCategories
        for group in groups {
            #expect(!SourceCatalogPresentationPolicy.isCategoryExpanded(
                group.category,
                query: "",
                manuallyExpanded: initial.subtracting([group.category])
            ))
            #expect(SourceCatalogPresentationPolicy.isCategoryExpanded(
                group.category,
                query: "",
                manuallyExpanded: initial
            ))
        }

        let listed = Set(groups.flatMap(\.types))
        let expected = Set(MusicSourceType.catalogCases.filter {
            $0 != .local && $0 != .appleMusic && $0 != .appleMusicLibrary
        })
        #expect(listed == expected)
    }

    @Test("输入搜索词时自动展开命中分组，并兼容 DLNA、AList、115 等常见别名")
    func searchQueryFiltersAndAutoExpandsMatchingCategories() {
        #expect(SourceCatalogPresentationPolicy.isCategoryExpanded(
            .protocol,
            query: "dlna",
            manuallyExpanded: []
        ))

        let dlnaGroups = SourceCatalogPresentationPolicy.filteredGroups(query: "DLNA")
        #expect(dlnaGroups.flatMap(\.types).contains(.upnp))
        #expect(!dlnaGroups.flatMap(\.types).contains(.smb))

        let alistGroups = SourceCatalogPresentationPolicy.filteredGroups(query: "alist")
        #expect(alistGroups.flatMap(\.types) == [.openList])

        let pan115Groups = SourceCatalogPresentationPolicy.filteredGroups(query: "115")
        #expect(pan115Groups.flatMap(\.types) == [.pan115])

        let unmatched = SourceCatalogPresentationPolicy.filteredGroups(query: "nonexistent-source-xyz")
        #expect(unmatched.isEmpty)
    }

    @Test("本机与自动发现设备按关键词同步过滤")
    func filtersLocalSectionAndDiscoveredDevices() {
        #expect(SourceCatalogPresentationPolicy.matchesLocalSection(query: ""))
        #expect(SourceCatalogPresentationPolicy.matchesLocalSection(query: "Wi-Fi"))
        #expect(!SourceCatalogPresentationPolicy.matchesLocalSection(query: "Navidrome"))

        #expect(SourceCatalogPresentationPolicy.matchesDevice(
            name: "Living Room NAS",
            host: "192.168.1.50",
            sourceType: .upnp,
            query: "dlna"
        ))
        #expect(SourceCatalogPresentationPolicy.matchesDevice(
            name: "Onkyo Library",
            host: "192.168.1.88",
            sourceType: .navidrome,
            query: "192.168.1.88"
        ))
        #expect(!SourceCatalogPresentationPolicy.matchesDevice(
            name: "Onkyo Library",
            host: "192.168.1.88",
            sourceType: .navidrome,
            query: "Dropbox"
        ))
    }
}
