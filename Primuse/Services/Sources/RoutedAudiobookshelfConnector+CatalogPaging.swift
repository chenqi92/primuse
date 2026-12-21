import Foundation
import PrimuseKit

/// 多地址的 Audiobookshelf 源同样走分页暂存目录:转发到当前线路的连接器(同 `RoutedSubsonicConnector`)。
/// 走查读过的库、漂移观察由路由器逐个候选取回,不在这里。
extension RoutedAudiobookshelfConnector: ResumablePagedSongCatalogConnector {
    func stableSongCatalogRevision() async throws -> String? {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.stableSongCatalogRevision()
        }
    }

    func verificationItemIDs(from path: String, pageSize: Int) async throws -> [String] {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.verificationItemIDs(from: path, pageSize: pageSize)
        }
    }

    func preferredSongCatalogPageSize() async throws -> Int {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.preferredSongCatalogPageSize()
        }
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.songCatalogPage(from: path, offset: offset, pageSize: pageSize)
        }
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else {
                throw PagedSongCatalogError.unavailable
            }
            return try await scanner.songCatalogPage(from: path, offset: offset)
        }
    }

    func expectedSongCatalogCount() async throws -> Int? {
        try await routing.withRead { connector in
            guard let scanner = connector as? any ResumablePagedSongCatalogConnector else { return nil }
            return try await scanner.expectedSongCatalogCount()
        }
    }
}
