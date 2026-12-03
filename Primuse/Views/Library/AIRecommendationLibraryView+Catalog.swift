import Foundation
import PrimuseKit
import SwiftUI

extension AIRecommendationLibraryView {
    nonisolated static func columnCount(
        forWidth width: CGFloat,
        minimumWidth: CGFloat,
        spacing: CGFloat = 24
    ) -> Int {
        guard width.isFinite, width > 0, minimumWidth > 0 else { return 1 }
        return max(1, Int((width + spacing) / (minimumWidth + spacing)))
    }

    nonisolated static func shouldShowActionableStatus(
        feedback: AIRecommendationFeedback,
        isPartial: Bool,
        isLoadingMore: Bool,
        loadMoreFailed: Bool,
        hasOrderedSongs: Bool
    ) -> Bool {
        if isLoadingMore || (loadMoreFailed && hasOrderedSongs) {
            return false
        }
        if isPartial { return true }
        switch feedback {
        case .needsConsent, .localFallback, .loading:
            return true
        case .idle, .success:
            return false
        }
    }

    @MainActor
    static func localRecommendations(
        in library: MusicLibrary,
        limit: Int,
        holdTimeout: Duration = .seconds(60)
    ) async -> [MusicDiscoveryResult]? {
        _ = holdTimeout
        await waitForCatalogOpeningIfNeeded(library)
        return await MusicDiscoveryEngine.catalogDailyRecommendations(
            in: library, limit: limit, freshness: .current
        )
    }

    @MainActor
    static func waitForCatalogOpeningIfNeeded(_ library: MusicLibrary, timeout: Duration = .seconds(3)) async {
        if !library.isUsable {
            _ = await library.whenUsable(timeout: timeout)
        }
        guard let host = library.catalogHost else { return }
        let deadline = ContinuousClock.now + timeout
        while (!host.revisions.isReadable || host.songLookup() == nil),
              !host.mirror.readsAreFrozen,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
            if Task.isCancelled { return }
        }
    }

    @MainActor
    static func libraryRevisionKey(_ library: MusicLibrary) -> String {
        "catalog-\(MusicDiscoveryEngine.catalogForYouRevision(library))"
    }
}

/// 智能推荐候选总数有固定上限（<= 100 首），直接用非惰性的分栏行栈排布：
/// 避免外层 `LazyVStack` 套内层 `LazyVGrid` 在翻页追加时触发异步渲染线程把可见区域置空成黑底。
struct AIRecommendationAdaptiveGrid<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    let minimumColumnWidth: CGFloat
    var maximumSingleColumnWidth: CGFloat = 640
    var columnSpacing: CGFloat = 24
    let cell: (Int, Item) -> Cell

    @State private var columnCount = 1

    var body: some View {
        let columns = max(1, columnCount)
        let rowCount = (items.count + columns - 1) / columns
        let minimumWidth = minimumColumnWidth
        let spacing = columnSpacing
        VStack(alignment: .leading, spacing: 0) {
            if columns == 1 {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    cell(index, item)
                        .frame(maxWidth: maximumSingleColumnWidth, alignment: .leading)
                }
            } else {
                ForEach(0..<rowCount, id: \.self) { row in
                    HStack(alignment: .top, spacing: spacing) {
                        ForEach(0..<columns, id: \.self) { column in
                            let index = row * columns + column
                            if index < items.count {
                                cell(index, items[index])
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: Int.self) { proxy in
            AIRecommendationLibraryView.columnCount(
                forWidth: proxy.size.width,
                minimumWidth: minimumWidth,
                spacing: spacing
            )
        } action: { next in
            if columnCount != next { columnCount = next }
        }
    }
}

struct AIRecommendationSkeletonItem: Identifiable {
    let id: Int
}
