import Foundation
import PrimuseKit

/// Google Drive 的变更推送:起始游标与按游标对账(整盘源按文件夹归属与子树增量,已选文件源只看文件)。
extension GoogleDriveSource {
    func initialChangeCursors(for roots: [String]) async throws -> [String: String] {
        let token = try await getToken()
        var components = URLComponents(string: "\(Self.apiBase)/changes/startPageToken")!
        components.queryItems = [.init(name: "supportsAllDrives", value: "true")]
        let requestURL = components.url!
        let (data, http) = try await helper.withTokenRetry(
            initialToken: token,
            refresh: refreshToken
        ) { @Sendable tok in
            try await self.helper.makeAuthorizedRequest(url: requestURL, accessToken: tok)
        }
        guard http.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cursor = json["startPageToken"] as? String,
              !cursor.isEmpty else {
            throw CloudDriveError.apiError(http.statusCode, "Google Drive startPageToken")
        }
        return ["account": cursor]
    }

    func changes(
        since cursors: [String: String],
        roots: [String],
        index: SourceSyncIndex
    ) async throws -> IncrementalSourceChanges {
        guard var pageToken = cursors["account"], !pageToken.isEmpty else {
            return IncrementalSourceChanges(cursors: cursors, requiresDeepScan: true)
        }
        // 半迁移(令牌和配置对不上)时整轮对账不做,和列目录一样抛「需要重新选择文件」。
        for root in roots { _ = try await resolvedAccessMode(forPath: root) }
        let accessMode = try await resolvedAccessMode(forPath: nil)
        var events: [GoogleDriveIncrementalChangePlanner.Event] = []
        var seenPageTokens: Set<String> = []
        var finalCursor: String?

        repeat {
            guard CloudPaginationTokenPolicy.canAdvance(
                to: pageToken,
                seenTokens: seenPageTokens
            ) else {
                throw CloudDriveError.invalidResponse
            }
            seenPageTokens.insert(pageToken)

            let token = try await getToken()
            var components = URLComponents(string: "\(Self.apiBase)/changes")!
            components.queryItems = [
                .init(name: "pageToken", value: pageToken),
                .init(name: "pageSize", value: "1000"),
                .init(name: "includeRemoved", value: "true"),
                .init(name: "supportsAllDrives", value: "true"),
                .init(name: "includeItemsFromAllDrives", value: "true"),
                .init(name: "fields", value: "nextPageToken,newStartPageToken,changes(fileId,removed,file(id,name,mimeType,size,modifiedTime,md5Checksum,headRevisionId,parents,trashed))"),
            ]
            let requestURL = components.url!
            let (data, http) = try await helper.withTokenRetry(
                initialToken: token,
                refresh: refreshToken
            ) { @Sendable tok in
                try await self.helper.makeAuthorizedRequest(url: requestURL, accessToken: tok)
            }
            if http.statusCode == 410 {
                return IncrementalSourceChanges(
                    cursors: cursors,
                    requiresDeepScan: true
                )
            }
            guard http.statusCode == 200 else {
                throw CloudDriveError.apiError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
            }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let entries = json["changes"] as? [[String: Any]] ?? []
            for change in entries {
                guard let fileID = change["fileId"] as? String else { continue }
                let file = change["file"] as? [String: Any]
                let removed = change["removed"] as? Bool == true || file?["trashed"] as? Bool == true
                if !removed, file == nil { continue }
                let isFolder = (file?["mimeType"] as? String) == "application/vnd.google-apps.folder"
                let parent = (file?["parents"] as? [String])?.first
                events.append(.init(
                    fileID: fileID,
                    name: file?["name"] as? String,
                    isFolder: isFolder,
                    isRemoved: removed,
                    parentID: parent
                ))
            }
            if let next = json["nextPageToken"] as? String, !next.isEmpty {
                pageToken = next
            } else {
                finalCursor = json["newStartPageToken"] as? String
                pageToken = ""
            }
        } while !pageToken.isEmpty

        guard let finalCursor, !finalCursor.isEmpty else {
            throw CloudDriveError.invalidResponse
        }

        let plan = try await GoogleDriveIncrementalChangePlanner.plan(
            events: events,
            roots: roots,
            accessMode: accessMode,
            index: index
        ) { [self] parentID, normalizedRoots, knownCache in
            try await self.resolveAncestry(
                for: parentID,
                roots: normalizedRoots,
                cached: knownCache
            )
        }
        return IncrementalSourceChanges(
            cursors: ["account": finalCursor],
            changedParentPaths: plan.changedParentPaths,
            changedSubtreeRoots: plan.changedSubtreeRoots,
            deletedStableKeys: plan.deletedStableKeys,
            requiresDeepScan: plan.requiresDeepScan
        )
    }

    private func resolveAncestry(
        for folderID: String,
        roots: Set<String>,
        cached: [String: Bool]
    ) async throws -> (inScope: Bool, updates: [String: Bool]) {
        var current: String? = folderID
        var chain: [String] = []
        var visited: Set<String> = []
        var resolved: Bool?

        for _ in 0..<128 {
            guard let id = current else {
                resolved = false
                break
            }
            guard visited.insert(id).inserted else {
                throw CloudDriveError.invalidResponse
            }
            if roots.contains(id) {
                resolved = true
                break
            }
            if let cachedValue = cached[id] {
                resolved = cachedValue
                break
            }
            chain.append(id)
            let token = try await getToken()
            var components = URLComponents(string: "\(Self.apiBase)/files/\(id)")!
            components.queryItems = [
                .init(name: "fields", value: "id,parents,trashed"),
                .init(name: "supportsAllDrives", value: "true"),
            ]
            let requestURL = components.url!
            let (data, http) = try await helper.withTokenRetry(
                initialToken: token,
                refresh: refreshToken
            ) { @Sendable tok in
                try await self.helper.makeAuthorizedRequest(url: requestURL, accessToken: tok)
            }
            if http.statusCode == 404 {
                resolved = false
                break
            }
            guard http.statusCode == 200 else {
                throw CloudDriveError.apiError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CloudDriveError.invalidResponse
            }
            if json["trashed"] as? Bool == true {
                resolved = false
                break
            }
            current = (json["parents"] as? [String])?.first
            if current == nil {
                resolved = false
                break
            }
        }

        // Fail closed on depth cap exhaustion so unresolved ancestry never prunes existing songs.
        guard let inScope = resolved else {
            throw CloudDriveError.invalidResponse
        }

        var updates: [String: Bool] = [:]
        updates.reserveCapacity(chain.count)
        for id in chain {
            updates[id] = inScope
        }
        return (inScope, updates)
    }
}
