import SwiftUI
import XCTest
@testable import Primuse

/// 书架、「在听」一排的书本菜单包在 `DeferredMenuItems` 里:摆出一屏格子时不建菜单内容,打开菜单时才建。
/// 不包的话 `contextMenu`、`Menu` 建视图时就调用内容闭包,一屏十几本书的整份菜单在切到这一面的那一帧全建一遍。
@MainActor
final class DeferredMenuItemsTests: XCTestCase {
    func testWrappedMenusAreNotBuiltWhileLayingOutCells() async throws {
        let counter = MenuBuildCounter()
        try await host(MenuGrid(count: 20, defers: true, counter: counter))
        XCTAssertEqual(counter.built, 0, "a cell on screen must not build its menu until the menu opens")
    }

    func testUnwrappedMenusAreBuiltForEveryCell() async throws {
        let counter = MenuBuildCounter()
        try await host(MenuGrid(count: 20, defers: false, counter: counter))
        XCTAssertGreaterThanOrEqual(counter.built, 20, "without the wrapper both menus are built with each cell")
    }

    private func host(_ view: some View) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController?.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
    }
}

@MainActor
private final class MenuBuildCounter {
    var built = 0
}

private struct MenuGrid: View {
    let count: Int
    let defers: Bool
    let counter: MenuBuildCounter

    var body: some View {
        VStack {
            ForEach(0..<count, id: \.self) { index in
                Text(verbatim: "Book \(index)")
                    .contextMenu { items(index) }
                    .overlay(alignment: .topTrailing) {
                        Menu { items(index) } label: { Image(systemName: "ellipsis") }
                    }
            }
        }
    }

    @ViewBuilder
    private func items(_ index: Int) -> some View {
        if defers {
            DeferredMenuItems { menu(index) }
        } else {
            menu(index)
        }
    }

    @ViewBuilder
    private func menu(_ index: Int) -> some View {
        let _ = counter.built += 1
        Button {} label: { Text(verbatim: "Play \(index)") }
    }
}
