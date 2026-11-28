import PrimuseKit
import XCTest
@testable import Primuse

/// U10:Mac 主窗口各入口落到哪种页 —— 侧栏的「音乐源」与单个源、标题栏「工具」的四个弹框 —— 以及它们的显示规则:
/// 音乐源、单个源、歌词转换、重复歌曲、缓存同步读目录(或不读曲库),随可用就画;设备互传自 U12 起也从目录列,
/// 随可用就画。新建智能歌单、AI 歌单的编辑器读目录,收用户输入(模型被放掉时挂着不拆)。
@MainActor
final class MacPageKindRoutingTests: XCTestCase {
    func testSourcesToolsAndEditorsRouteToTheirReadiness() {
        XCTAssertEqual(MacRoute.sources.pageKind, .sources)
        XCTAssertEqual(MacRoute.source("a-source").pageKind, .source)
        XCTAssertEqual(MacRoute.section(.releaseDate).pageKind, .section(.releaseDate))
        for route in [MacRoute.sources, .source("a-source"), .section(.releaseDate)] {
            XCTAssertEqual(route.pageKind.readiness, .catalog, "\(route)")
        }
        for tool in MacTool.allCases {
            let kind = tool.pageKind
            if tool == .deviceTransfer {
                XCTAssertEqual(kind, .transferTool)
                XCTAssertEqual(kind.readiness, .catalog, "U12: the send side lists each source from the catalog")
                XCTAssertTrue(MacPageKind.showsContent(kind.readiness, isUsable: true, isReady: false))
            } else {
                XCTAssertEqual(kind, .tool, "\(tool)")
                XCTAssertEqual(kind.readiness, .catalog, "\(tool)")
                XCTAssertTrue(MacPageKind.showsContent(kind.readiness, isUsable: true, isReady: false), "\(tool)")
            }
        }
        XCTAssertEqual(MacPageKind.smartPlaylistEditor.readiness, .catalog)
        XCTAssertTrue(MacPageKind.smartPlaylistEditor.keepsInputOnRelease)
    }
}
