import CoreGraphics
import PrimuseKit
import XCTest
@testable import Primuse

/// 首页换面重建时：没量过就一次建完；量过的按上次的位置把首屏以下的先占位，占位与上次同高，补建后不再占位。
@MainActor
final class HomeFaceStagingTests: XCTestCase {
    private let order: [HomeSectionKind] = [.continueSpaces, .startListening, .albumPick, .quickAccess, .forYou, .folders]

    private func context(
        face: String = "music", offset: CGFloat = 0, viewport: CGFloat = 800, width: CGFloat = 393, enabled: Bool = true
    ) -> HomeFaceStaging.Context {
        HomeFaceStaging.Context(face: face, scrollOffset: offset, viewportHeight: viewport, canvasWidth: width, isEnabled: enabled)
    }

    private func memory(width: CGFloat = 393) -> HomeFaceStagingMemory {
        let memory = HomeFaceStagingMemory()
        let frames: [(HomeSectionKind, CGFloat, CGFloat)] = [
            (.continueSpaces, 480, 0), (.startListening, 480, 250), (.albumPick, 754, 300),
            (.quickAccess, 1078, 400), (.forYou, 1502, 320), (.folders, 1846, 500),
        ]
        for (section, top, height) in frames {
            memory.record(face: "music", canvasWidth: width, section: section,
                          frame: CGRect(x: 0, y: top, width: width, height: height))
        }
        return memory
    }

    func testFirstVisitBuildsEverything() {
        let session = HomeFaceStagingSession(context: context(), sections: order, memory: HomeFaceStagingMemory())
        XCTAssertTrue(session.deferredOrder.isEmpty)
        XCTAssertTrue(order.allSatisfy(session.isBuilt))
    }

    func testBelowTheFirstScreenWaitsWithTheSameHeight() {
        let session = HomeFaceStagingSession(context: context(), sections: order, memory: memory())
        XCTAssertEqual(session.deferredOrder, [.quickAccess, .forYou, .folders])
        XCTAssertTrue(session.isBuilt(.startListening))
        XCTAssertTrue(session.isBuilt(.albumPick))
        XCTAssertFalse(session.isBuilt(.forYou))
        XCTAssertEqual(session.placeholderHeight(.forYou), 320)
        session.release(.forYou)
        XCTAssertTrue(session.isBuilt(.forYou))
        XCTAssertFalse(session.isBuilt(.folders))
    }

    func testRestoredScrollPositionBuildsWhatIsAboveIt() {
        let session = HomeFaceStagingSession(context: context(offset: 900), sections: order, memory: memory())
        XCTAssertEqual(session.deferredOrder, [.folders])
    }

    func testOtherWidthOrEditorBuildsEverything() {
        XCTAssertTrue(HomeFaceStagingSession(context: context(width: 852), sections: order, memory: memory()).deferredOrder.isEmpty)
        XCTAssertTrue(HomeFaceStagingSession(context: context(enabled: false), sections: order, memory: memory()).deferredOrder.isEmpty)
        XCTAssertTrue(HomeFaceStagingSession(context: context(viewport: 0), sections: order, memory: memory()).deferredOrder.isEmpty)
        XCTAssertTrue(HomeFaceStagingSession(context: context(face: "overview"), sections: order, memory: memory()).deferredOrder.isEmpty)
    }

    func testContinueSpacesNeverWaits() {
        let memory = HomeFaceStagingMemory()
        memory.record(face: "music", canvasWidth: 393, section: .continueSpaces, frame: CGRect(x: 0, y: 2000, width: 393, height: 120))
        let session = HomeFaceStagingSession(context: context(), sections: [.continueSpaces], memory: memory)
        XCTAssertTrue(session.deferredOrder.isEmpty)
    }

    func testNewWidthDropsTheOldRecord() {
        let memory = memory()
        memory.record(face: "music", canvasWidth: 852, section: .forYou, frame: CGRect(x: 0, y: 900, width: 852, height: 300))
        XCTAssertEqual(memory.frames(face: "music", canvasWidth: 852).count, 1)
        XCTAssertTrue(memory.frames(face: "music", canvasWidth: 393).isEmpty)
    }

    func testDisabledSessionDoesNotRecord() {
        let memory = HomeFaceStagingMemory()
        let session = HomeFaceStagingSession(context: context(enabled: false), sections: order, memory: memory)
        session.record(.forYou, frame: CGRect(x: 0, y: 900, width: 393, height: 300), memory: memory)
        XCTAssertTrue(memory.frames(face: "music", canvasWidth: 393).isEmpty)
    }
}
