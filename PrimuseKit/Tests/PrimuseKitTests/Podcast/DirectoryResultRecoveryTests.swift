import Foundation
import Testing
@testable import PrimuseKit

struct DirectoryResultRecoveryTests {
    @Test func firstUsableShowOwnsTheID() throws {
        let body = #"""
        {"results":[
          {"collectionId":10,"collectionName":"\u2003"},
          {"kind":"song","collectionId":11,"collectionName":"Not a show"},
          {"collectionId":0,"trackId":11,"collectionName":" ","trackName":"  Night Sky  "},
          {"collectionId":10,"collectionName":"Rainy Day","artistName":"Cloud"},
          {"collectionId":11,"collectionName":"Another title"},
          {"trackId":-7,"trackName":"Ignored"}
        ]}
        """#
        let shows = try PodcastDirectory.decodeSearch(Data(body.utf8))
        #expect(shows.map(\.id) == [11, 10])
        #expect(shows.map(\.title) == ["Night Sky", "Rainy Day"])
        #expect(shows.last?.author == "Cloud")
        #expect(shows.first?.feedURL == nil)
    }

    @Test func invalidChartEntriesDoNotHideSubsequentShows() throws {
        let body = #"""
        {"feed":{"entry":[
          {"id":{"attributes":{"im:id":"3"}},"im:name":{"label":"\n"}},
          {"id":{"attributes":{"im:id":"0"}},"im:name":{"label":"Zero"}},
          {"id":{"attributes":{"im:id":" 3 "}},"im:name":{"label":" Quiet Sky "}},
          {"id":{"attributes":{"im:id":"3"}},"im:name":{"label":"Other"}}
        ]}}
        """#
        let shows = try PodcastDirectory.decodeChart(Data(body.utf8))
        #expect(shows.map(\.id) == [3])
        #expect(shows.map(\.title) == ["Quiet Sky"])
    }
}
