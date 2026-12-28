import Foundation
import PrimuseKit

/// WebDAV RFC 6578 `sync-collection` 增量同步与独立的删歌复核会话。
extension WebDAVSource: IncrementalMusicSourceConnector {
    nonisolated var requiresMandatoryChangeCursor: Bool { false }

    nonisolated func hasUsableChangeCursors(_ cursors: [String: String], roots: [String]) -> Bool {
        WebDAVSyncCollectionPolicy.hasUsableCursors(cursors, roots: roots)
    }

    func initialChangeCursors(for roots: [String]) async throws -> [String: String] {
        guard !roots.isEmpty else { return [:] }
        try await connect()
        guard try await serverSupportsSyncCollection() else { return [:] }

        var cursors: [String: String] = [:]
        for root in roots {
            try Task.checkCancellation()
            guard let token = try await probeSyncToken(forRoot: root) else {
                return [:]
            }
            cursors[WebDAVSyncCollectionPolicy.cursorKey(forRoot: root)] = token
        }
        cursors[WebDAVSyncCollectionPolicy.checkedAtCursorKey] = String(Date().timeIntervalSince1970)
        return cursors
    }

    func changes(
        since cursors: [String: String],
        roots: [String],
        index: SourceSyncIndex
    ) async throws -> IncrementalSourceChanges {
        let fallback = IncrementalSourceChanges(cursors: cursors, requiresDeepScan: true)
        guard WebDAVSyncCollectionPolicy.hasUsableCursors(cursors, roots: roots) else {
            return fallback
        }
        try await connect()
        let baseURL = try serverURL()

        var nextCursors = cursors
        var reportsByRoot: [(root: String, report: WebDAVSyncCollectionPolicy.SyncReport)] = []
        for root in roots {
            try Task.checkCancellation()
            let key = WebDAVSyncCollectionPolicy.cursorKey(forRoot: root)
            guard let token = cursors[key], !token.isEmpty else {
                return fallback
            }
            guard let report = try await fetchSyncCollectionReport(forRoot: root, syncToken: token) else {
                return fallback
            }
            nextCursors[key] = report.nextSyncToken
            reportsByRoot.append((root: root, report: report))
        }

        let plan = WebDAVSyncCollectionPolicy.planChanges(
            reportsByRoot: reportsByRoot,
            baseURL: baseURL,
            basePath: basePath,
            index: index
        )
        if plan.requiresDeepScan {
            return fallback
        }
        return IncrementalSourceChanges(
            cursors: nextCursors,
            changedParentPaths: plan.changedParentPaths,
            changedSubtreeRoots: plan.changedSubtreeRoots,
            deletedStableKeys: plan.deletedStableKeys,
            requiresDeepScan: false
        )
    }

    /// 用一条独立的一次性连接做删歌复核，不重置共享的 8 路 `directorySession`，
    /// 同时完整复用 `directoryListingTurns`、401 退避与 429 限流策略。
    func listFiles(
        at path: String,
        confirmingPreviouslyObservedPaths paths: Set<String>
    ) async throws -> [RemoteFileItem] {
        let generation = connectionGeneration
        let first = try await listFiles(at: path)
        try Task.checkCancellation()
        guard connectionGeneration == generation else { throw CancellationError() }
        let firstMissing = WebDAVDirectoryListingConfirmationPolicy.missingPaths(
            previouslyObserved: paths,
            listed: Set(first.map(\.path))
        )
        guard !firstMissing.isEmpty else { return first }

        let second = try await listFilesForIndependentConfirmation(at: path)
        try Task.checkCancellation()
        let secondMissing = WebDAVDirectoryListingConfirmationPolicy.missingPaths(
            previouslyObserved: paths,
            listed: Set(second.map(\.path))
        )
        guard WebDAVDirectoryListingConfirmationPolicy.acceptsIndependentConfirmation(
            firstMissing: firstMissing,
            secondMissing: secondMissing
        ) else {
            throw SourceError.connectionFailed(
                "WebDAV directory changed while confirming removed files"
            )
        }
        return second
    }

    func listFilesForIndependentConfirmation(at path: String) async throws -> [RemoteFileItem] {
        guard isConnected else {
            throw SourceError.connectionFailed("Not connected")
        }
        let generation = connectionGeneration
        let confirmationSession = makeTransportSession()
        defer { confirmationSession.finishTasksAndInvalidate() }

        var completedRateLimitWaits = 0
        var completedRejectionRetries = 0
        while true {
            try Task.checkCancellation()
            guard connectionGeneration == generation else { throw CancellationError() }
            do {
                let turns = directoryListingTurns
                try await turns?.acquire()
                defer { if let turns { Task { await turns.release() } } }
                return try await listFilesUsingTrustedTransport(
                    at: path,
                    completedRateLimitWaits: completedRateLimitWaits,
                    separatesUnauthorized: true,
                    overrideSession: confirmationSession
                )
            } catch {
                guard connectionGeneration == generation else { throw CancellationError() }
                if OperationCancellationPolicy.isCancellation(error) {
                    throw CancellationError()
                }
                if error is WebDAVDirectoryUnauthorized {
                    guard let delay = WebDAVDirectoryRejectionPolicy.retryDelay(
                        credentialsAcceptedOnThisConnection: directoryCredentialsAccepted == generation,
                        completedRetries: completedRejectionRetries
                    ) else { throw SourceError.authenticationFailed }
                    completedRejectionRetries += 1
                    if directoryListingTurns == nil {
                        directoryListingTurns = WebDAVDirectoryListingTurns()
                    }
                    try await directoryTiming.sleep(delay)
                    continue
                }
                if let status = error as? RemoteDirectoryHTTPStatusError, status.isRateLimited {
                    guard let delay = RemoteDirectoryRateLimitPolicy.delay(
                        completedWaits: completedRateLimitWaits,
                        retryAfter: status.retryAfter
                    ) else { throw status }
                    completedRateLimitWaits += 1
                    try await directoryTiming.sleep(delay)
                    continue
                }
                if let status = error as? RemoteDirectoryHTTPStatusError {
                    throw SourceError.connectionFailed(status.localizedDescription)
                }
                throw error
            }
        }
    }

    private func serverSupportsSyncCollection() async throws -> Bool {
        var rootURL = try serverURL()
        if !rootURL.absoluteString.hasSuffix("/") {
            rootURL = URL(string: rootURL.absoluteString + "/") ?? rootURL
        }
        let request = try makeWebDAVRequest(url: rootURL, method: "OPTIONS")
        let (_, statusCode, davHeader) = try await executeSyncRequest(request, url: rootURL)
        guard (200...299).contains(statusCode) else {
            return false
        }
        return WebDAVSyncCollectionPolicy.optionsSupportsSyncCollection(davHeader: davHeader)
    }

    private func probeSyncToken(forRoot root: String) async throws -> String? {
        var directoryURL = try fileURL(for: root)
        if !directoryURL.absoluteString.hasSuffix("/") {
            directoryURL = URL(string: directoryURL.absoluteString + "/") ?? directoryURL
        }
        var request = try makeWebDAVRequest(url: directoryURL, method: "PROPFIND")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = WebDAVSyncCollectionPolicy.probeSyncTokenRequestBody

        let (data, statusCode, _) = try await executeSyncRequest(request, url: directoryURL)
        guard (200...299).contains(statusCode),
              let probe = WebDAVSyncCollectionPolicy.parseSyncTokenProbe(data),
              probe.supportsSyncCollection,
              let token = probe.syncToken,
              !token.isEmpty else {
            return nil
        }
        return token
    }

    private func fetchSyncCollectionReport(
        forRoot root: String,
        syncToken: String
    ) async throws -> WebDAVSyncCollectionPolicy.SyncReport? {
        var directoryURL = try fileURL(for: root)
        if !directoryURL.absoluteString.hasSuffix("/") {
            directoryURL = URL(string: directoryURL.absoluteString + "/") ?? directoryURL
        }
        var request = try makeWebDAVRequest(url: directoryURL, method: "REPORT")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = WebDAVSyncCollectionPolicy.syncCollectionRequestBody(syncToken: syncToken)

        let (data, statusCode, _) = try await executeSyncRequest(request, url: directoryURL)
        guard (200...299).contains(statusCode) else {
            // 403/404/409/412/501/507 (expired token, unsupported report, truncated) -> fail closed to full scan.
            return nil
        }
        return WebDAVSyncCollectionPolicy.parseSyncCollectionReport(data)
    }

    private func executeSyncRequest(
        _ request: URLRequest,
        url: URL
    ) async throws -> (data: Data, statusCode: Int, davHeader: String?) {
        guard let quota = WebDAVDirectoryRequestPolicy.quota(url: url, username: username) else {
            throw URLError(.badURL)
        }
        let generation = connectionGeneration
        let timing = directoryTiming
        return try await quotaRegistry.execute(for: quota, replay: .never) { [request] in
            let (data, response) = try await self.directoryResponse(for: request, generation: generation)
            guard let http = response as? HTTPURLResponse else {
                throw SourceError.connectionFailed("Invalid WebDAV sync-collection response")
            }
            if http.statusCode == 401 { throw SourceError.authenticationFailed }
            if http.statusCode == 429 || (http.statusCode == 503 && HTTPResponseFailure.retryDelay(from: http, now: timing.date()) != nil) {
                throw WebDAVDirectoryRequestPolicy.failure(
                    statusCode: http.statusCode,
                    retryAfter: HTTPResponseFailure.retryDelay(from: http, now: timing.date()),
                    completedWaits: 0
                )
            }
            return (data, http.statusCode, http.value(forHTTPHeaderField: "DAV"))
        }
    }
}
