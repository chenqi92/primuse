import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 资料库各页的搜索：页面是 ScrollView，一滑就要收起键盘，底下的播放条才点得到。
@MainActor
final class LibraryPageFindKeyboardTests: XCTestCase {
    func testScrollingTheResultsClosesTheKeyboard() async throws {
        for mode in AppNavigationMode.allCases {
            try await assertClosesOnDrag("page, \(mode)", mode: mode) { rows in
                rows.libraryPageFind(text: .constant("harbour"), prompt: "filter_songs_placeholder")
            }
        }
        try await assertClosesOnDrag("detail", mode: .standard) { rows in
            rows.libraryDetailFind(
                isPresented: .constant(true), text: .constant("harbour"), prompt: "filter_songs_placeholder"
            )
        }
    }

    private func assertClosesOnDrag(
        _ what: String, mode navigation: AppNavigationMode, _ find: (AnyView) -> some View
    ) async throws {
        let rows = AnyView(ScrollView {
            LazyVStack { ForEach(0..<80, id: \.self) { Text(verbatim: "Row \($0)") } }
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { find(rows) }.environment(\.appNavigationMode, navigation)
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        var list: UIScrollView?
        for _ in 0..<150 where list == nil {
            try await Task.sleep(for: .milliseconds(20))
            list = Self.scrollViews(in: window).first { $0.contentSize.height > $0.bounds.height && $0.bounds.height > 300 }
        }
        let mode = try XCTUnwrap(list, what).keyboardDismissMode
        XCTAssertTrue([.onDrag, .onDragWithAccessory].contains(mode), "\(what): \(mode.rawValue)")
    }

    private static func scrollViews(in view: UIView) -> [UIScrollView] {
        ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollViews(in: $0) }
    }
}
