import Foundation
import Testing
@testable import PrimuseKit

@Suite("Artist page section layout")
struct ArtistPageSectionLayoutTests {
    @Test("没存过、坏掉的存档都是默认:iPhone 照原来的先后,Mac 与电视各自去掉没有的块")
    func defaultMatchesTheOriginalPages() {
        for raw in ["", "not json", "{}", "[]"] {
            let layout = ArtistPageSectionLayout.decode(raw)
            #expect(layout == ArtistPageSectionLayout(), "\(raw)")
            #expect(layout.isDefault)
            #expect(layout.encoded.isEmpty)
        }
        let layout = ArtistPageSectionLayout()
        #expect(ArtistPageSectionLayout.storageKey == "primuse.artist.pageSections.v1")
        #expect(Set(ArtistPageSectionLayout.defaultOrder) == Set(ArtistPageSection.allCases))
        #expect(ArtistPageSectionLayout.defaultOrder.count == ArtistPageSection.allCases.count)
        #expect(layout.visibleSections(on: .iOS) == [
            .latestRelease, .popular, .mostPlayedAlbums, .albums, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])
        #expect(layout.visibleSections(on: .macOS) == [
            .popular, .mostPlayedAlbums, .albums, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])
        #expect(layout.visibleSections(on: .tvOS) == [.albums, .singlesAndEPs, .liveAlbums, .appearsOn])
    }

    @Test("顺序与显隐原样读回")
    func roundTripsOrderAndHidden() {
        var layout = ArtistPageSectionLayout()
        layout.move(fromOffsets: IndexSet(integer: 3), toOffset: 0, on: .iOS)
        layout.setVisible(false, for: .mostPlayedAlbums)
        let raw = layout.encoded
        #expect(!raw.isEmpty)
        #expect(raw.contains(#""hidden":["mostPlayedAlbums"]"#))

        let decoded = ArtistPageSectionLayout.decode(raw)
        #expect(decoded == layout)
        #expect(decoded.order == [
            .albums, .latestRelease, .popular, .mostPlayedAlbums, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])
        #expect(!decoded.isVisible(.mostPlayedAlbums))
        #expect(decoded.visibleSections(on: .iOS) == [
            .albums, .latestRelease, .popular, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])
    }

    @Test("认不出的名字丢掉、重复的只留第一个")
    func dropsUnknownAndDuplicateValues() {
        let raw = #"{"order":["appearsOn","future","popular","appearsOn","latestRelease","albums","singlesAndEPs","liveAlbums","mostPlayedAlbums"],"hidden":["gone","liveAlbums","liveAlbums"]}"#
        let layout = ArtistPageSectionLayout.decode(raw)
        #expect(layout.order == [
            .appearsOn, .popular, .latestRelease, .albums, .singlesAndEPs, .liveAlbums, .mostPlayedAlbums,
        ])
        #expect(layout.hidden == [.liveAlbums])
    }

    @Test("存档里缺的块插回默认顺序里前一个邻居的后面,默认显示")
    func insertsMissingSectionsAtTheirDefaultPlace() {
        let layout = ArtistPageSectionLayout.decode(#"{"order":["appearsOn","albums","popular"]}"#)
        #expect(layout.order == [
            .latestRelease, .appearsOn, .albums, .singlesAndEPs, .liveAlbums, .popular, .mostPlayedAlbums,
        ])
        #expect(layout.hidden.isEmpty)

        // 新版本加的一块(这里假装是「最常听的专辑」)跟着它默认的前一块走,哪怕那一块被挪到了最后。
        let older = ArtistPageSectionLayout.decode(
            #"{"order":["latestRelease","albums","singlesAndEPs","liveAlbums","appearsOn","popular"],"hidden":["appearsOn"]}"#
        )
        #expect(older.order.suffix(2) == [.popular, .mostPlayedAlbums])
        #expect(older.isVisible(.mostPlayedAlbums))
        #expect(!older.isVisible(.appearsOn))
    }

    @Test("关掉的块不画,编辑页照样列出;全部打开又回到默认")
    func hiddenSectionsAreSkippedButStillListed() {
        var layout = ArtistPageSectionLayout()
        layout.setVisible(false, for: .popular)
        layout.setVisible(false, for: .latestRelease)
        #expect(layout.sections(on: .iOS) == ArtistPageSectionLayout.defaultOrder)
        #expect(layout.visibleSections(on: .iOS) == [.mostPlayedAlbums, .albums, .singlesAndEPs, .liveAlbums, .appearsOn])
        #expect(layout.visibleSections(on: .macOS) == [.mostPlayedAlbums, .albums, .singlesAndEPs, .liveAlbums, .appearsOn])
        #expect(!layout.isDefault)
        #expect(ArtistPageSectionLayout.decode(layout.encoded) == layout)

        layout.setVisible(true, for: .popular)
        layout.setVisible(true, for: .latestRelease)
        #expect(layout.isDefault)
        #expect(layout.encoded.isEmpty)

        // 全部关掉也照存:页面上还剩「全部歌曲」那一行。
        for section in ArtistPageSection.allCases {
            layout.setVisible(false, for: section)
        }
        let decoded = ArtistPageSectionLayout.decode(layout.encoded)
        #expect(decoded.visibleSections(on: .iOS).isEmpty)
        #expect(decoded.hidden == Set(ArtistPageSection.allCases))
    }

    @Test("在一端拖动只在这一端列出的几块之间换位置,别的块原地不动")
    func movesOnlyAmongThePlatformsRows() {
        var layout = ArtistPageSectionLayout(order: [
            .popular, .latestRelease, .albums, .mostPlayedAlbums, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])
        // Mac 列出的是:常听、专辑、最常听的专辑……;把「常听」拖到「专辑」后面。
        layout.move(fromOffsets: IndexSet(integer: 0), toOffset: 2, on: .macOS)
        #expect(layout.order == [
            .albums, .latestRelease, .popular, .mostPlayedAlbums, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])

        var tv = ArtistPageSectionLayout()
        tv.move(fromOffsets: IndexSet(integer: 3), toOffset: 0, on: .tvOS)
        #expect(tv.order == [
            .latestRelease, .popular, .mostPlayedAlbums, .appearsOn, .albums, .singlesAndEPs, .liveAlbums,
        ])

        var untouched = ArtistPageSectionLayout()
        untouched.move(fromOffsets: IndexSet(integer: 9), toOffset: 0, on: .tvOS)
        untouched.move(fromOffsets: IndexSet(), toOffset: 2, on: .iOS)
        #expect(untouched.isDefault)

        var down = ArtistPageSectionLayout()
        down.move(fromOffsets: IndexSet(integer: 0), toOffset: 99, on: .iOS)
        #expect(down.order.last == .latestRelease)
    }

    @Test("页面上现成的几项按布局摆:关掉的、这一端没有的拿掉,同一块里保持原来的先后")
    func arrangesPageItems() {
        let layout = ArtistPageSectionLayout(
            order: [.appearsOn, .latestRelease, .popular, .mostPlayedAlbums, .albums, .singlesAndEPs, .liveAlbums],
            hidden: [.liveAlbums]
        )
        let items: [(ArtistPageSection, String)] = [
            (.albums, "a1"), (.liveAlbums, "live"), (.popular, "top"), (.appearsOn, "guest"), (.albums, "a2"),
        ]
        let onTV = layout.arranged(items, on: .tvOS, section: { $0.0 }).map { $0.1 }
        let onMac = layout.arranged(items, on: .macOS, section: { $0.0 }).map { $0.1 }
        #expect(onTV == ["guest", "a1", "a2"])
        #expect(onMac == ["guest", "top", "a1", "a2"])
    }

    @Test("三排发行与专辑分类一一对应,标题沿用分类的标题")
    func releaseShelvesMatchReleaseCategories() {
        for category in AlbumReleaseCategory.allCases {
            let section = ArtistPageSection(releaseCategory: category)
            #expect(section.releaseCategory == category)
            #expect(section.titleKey == category.titleKey)
        }
        #expect(ArtistPageSection.popular.releaseCategory == nil)
        #expect(ArtistPageSection.appearsOn.titleKey == "artist_appears_on")
        #expect(Set(ArtistPageSection.allCases.map(\.titleKey)).count == ArtistPageSection.allCases.count)
        #expect(ArtistPageSection.allCases.filter { $0.isAvailable(on: .tvOS) } == [
            .albums, .singlesAndEPs, .liveAlbums, .appearsOn,
        ])
        #expect(ArtistPageSection.allCases.filter { !$0.isAvailable(on: .macOS) } == [.latestRelease])
    }
}
