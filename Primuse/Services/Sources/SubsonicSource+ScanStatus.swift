import Foundation
import PrimuseKit

struct ScanStatusContainer: SubsonicResponseContainer {
    let status: String
    let error: SubsonicError?
    let scanStatus: SubsonicScanStatusPayload?

    enum CodingKeys: String, CodingKey {
        case status, error, scanStatus
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        error = try? c.decodeIfPresent(SubsonicError.self, forKey: .error)
        scanStatus = try? c.decodeIfPresent(SubsonicScanStatusPayload.self, forKey: .scanStatus)
    }
}

extension SubsonicSource {
    func fetchServerCatalogScanStatus(changedSince: Date?) async throws -> ServerCatalogScanStatus {
        try await connect()
        let container: ScanStatusContainer
        do {
            container = try await responseJSON("getScanStatus")
        } catch let statusError as SubsonicHTTPStatusError {
            switch statusError.statusCode {
            case 403, 404, 405, 410, 501:
                return ServerCatalogScanStatus(isScanning: false, itemCount: nil, lastCompletedScanAt: nil)
            case 401:
                throw SourceError.authenticationFailed
            default:
                if let failure = statusError.failure { throw failure }
                throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
            }
        } catch is DecodingError {
            return ServerCatalogScanStatus(isScanning: false, itemCount: nil, lastCompletedScanAt: nil)
        }
        guard container.status == "ok" else {
            if SubsonicResponseCompatibility.isAuthenticationError(container.error?.code) { throw SourceError.authenticationFailed }
            if container.error?.code == 50
                || Self.isServerScanAPIUnavailable(container.error?.message ?? "") {
                return ServerCatalogScanStatus(isScanning: false, itemCount: nil, lastCompletedScanAt: nil)
            }
            throw Self.error(from: container.error)
        }
        try Self.rejectFailedServerScan(container.scanStatus)
        let status = Self.scanStatus(from: container)
        lastObservedScanItemCount = status.itemCount
        return status
    }

    func expectedSongCatalogCount() async throws -> Int? {
        try await connect()
        if organizesByLibrary, !excludedLibraryIDs.isEmpty, libraryScope == nil {
            try await prepareLibraryScope(refreshing: false)
        }
        if let included = libraryScope?.includedLibraryIDs {
            return included.isEmpty ? 0 : nil
        }
        if let cached = lastObservedScanItemCount, cached > 0, let count = Int(exactly: cached) {
            return count
        }
        let status = try await fetchServerCatalogScanStatus(changedSince: nil)
        guard let count = status.itemCount, count > 0 else { return nil }
        return Int(exactly: count)
    }

    func requestServerCatalogScan() async throws -> ServerCatalogScanRequestResult {
        try await connect()
        do {
            let container: ScanStatusContainer = try await responseJSON(
                "startScan",
                query: [URLQueryItem(name: "fullScan", value: "false")]
            )
            guard container.status == "ok" else {
                if SubsonicResponseCompatibility.isAuthenticationError(container.error?.code) { throw SourceError.authenticationFailed }
                if container.error?.code == 50 {
                    return .permissionDenied
                }
                if Self.isServerScanAPIUnavailable(container.error?.message ?? "") {
                    return .unsupported
                }
                throw Self.error(from: container.error)
            }
            return .accepted(Self.scanStatus(from: container))
        } catch let statusError as SubsonicHTTPStatusError {
            switch statusError.statusCode {
            case 403:
                return .permissionDenied
            case 404, 405, 410, 501:
                return .unsupported
            case 401:
                throw SourceError.authenticationFailed
            default:
                throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
            }
        } catch let sourceError as SourceError {
            if case .connectionFailed(let detail) = sourceError,
               Self.isServerScanAPIUnavailable(detail) {
                return .unsupported
            }
            throw sourceError
        } catch is DecodingError {
            return .unsupported
        }
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await connect()
        guard SubsonicCatalogPagingPolicy.shouldUseDirectSongSearch(
            isOpenSubsonic: isOpenSubsonic,
            serverType: serverType
        ) else {
            throw PagedSongCatalogError.unavailable
        }
        let container: ScanStatusContainer
        do {
            container = try await responseJSON("getScanStatus")
        } catch let statusError as SubsonicHTTPStatusError {
            switch statusError.statusCode {
            case 403, 404, 405, 410, 501:
                throw PagedSongCatalogError.unavailable
            case 401:
                throw SourceError.authenticationFailed
            default:
                throw SourceError.connectionFailed("HTTP \(statusError.statusCode)")
            }
        } catch is DecodingError {
            // 轻量兼容服务或 JS 插件（如 Songloft jsplugin/subsonic）未实现 getScanStatus 时，
            // 不因缺少全局扫描标记中断扫库；无修订号即可继续尝试 search3 或自动回退专辑走查。
            return nil
        }
        guard container.status == "ok" else {
            if SubsonicResponseCompatibility.isAuthenticationError(container.error?.code) { throw SourceError.authenticationFailed }
            if container.error?.code == 50
                || Self.isDirectCatalogUnavailable(container.error?.message ?? "") {
                throw PagedSongCatalogError.unavailable
            }
            throw Self.error(from: container.error)
        }
        guard container.scanStatus?.scanning != true else {
            throw PagedSongCatalogError.serverScanInProgress
        }
        try Self.rejectFailedServerScan(container.scanStatus)
        lastObservedScanItemCount = container.scanStatus?.count
        let lastScan = container.scanStatus?.lastScan ?? ""
        let count = container.scanStatus?.count.map(String.init) ?? ""
        guard !lastScan.isEmpty else { return nil }
        return "\(lastScan)|\(count)"
    }

    static func scanStatus(from container: ScanStatusContainer) -> ServerCatalogScanStatus {
        ServerCatalogScanStatus(
            isScanning: container.scanStatus?.scanning ?? false,
            itemCount: container.scanStatus?.count,
            lastCompletedScanAt: container.scanStatus?.lastScan.flatMap(parseDate)
        )
    }

    static func rejectFailedServerScan(_ status: SubsonicScanStatusPayload?) throws {
        guard let detail = status?.error?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !detail.isEmpty else { return }
        throw SourceError.connectionFailed("Navidrome server scan failed: \(detail)")
    }
}
