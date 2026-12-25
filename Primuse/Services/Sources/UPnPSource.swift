import CryptoKit
import Darwin
import Foundation
import PrimuseKit

actor UPnPSource: SongScanningConnector {
    private static let maximumCatalogNodes = 10_000_000

    let sourceID: String

    /// 每条会话的基础配置；测试换成带假协议的配置。
    private let sessionConfiguration: @Sendable () -> URLSessionConfiguration
    private var mediaSession: SourceRequestSession?
    /// 只给 Browse 用。只有 Browse 自己失败或 `disconnect()` 才会重置它。
    private var catalogSession: SourceRequestSession?
    private let cacheDirectory: URL
    private var discoveredServers: [String: UPnPMediaServer] = [:]
    private var lastDiscoveryAt: Date?
    /// 最近一次确认服务器连得上的时间：发现到服务器，或者 Browse 成功。
    private var lastContactAt: Date?
    /// Set by `scanSongs` when a container moved while it was being paged.
    private var catalogDriftInLastWalk = false

    init(
        sourceID: String,
        sessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .default }
    ) {
        self.sourceID = sourceID
        self.sessionConfiguration = sessionConfiguration
        self.mediaSession = SourceRequestSession(Self.makeSession(sessionConfiguration))
        self.catalogSession = SourceRequestSession(Self.makeSession(sessionConfiguration))

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("primuse_upnp_cache")
            .appendingPathComponent(sourceID)
            .appendingPathComponent(MusicSourceSecurityRevision.cacheNamespace(for: sourceID))
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.cacheDirectory = cacheDirectory
    }

    func connect() async throws {
        // 扫描、播放、补信息、歌词共用这一个连接器，各自都先 connect()。服务器已知、刚联系过
        // 就不再重新发现（一轮 SSDP 要 3 秒，还要去拉局域网里每台设备的描述）；第一次连接、
        // 睡眠或换网之后隔得久了，照旧重新发现。
        if discoveredServers.isEmpty == false, let lastContactAt,
           Date().timeIntervalSince(lastContactAt) < Self.contactFreshness {
            return
        }
        _ = try await discoverServers(forceRefresh: true)
    }

    func disconnect() async {
        discoveredServers.removeAll()
        lastDiscoveryAt = nil
        lastContactAt = nil
        mediaSession?.invalidateAndCancel()
        mediaSession = nil
        catalogSession?.invalidateAndCancel()
        catalogSession = nil
    }

    /// 测试用：不走 SSDP，当作刚发现了这一台服务器。
    func registerServerForTesting(id: String, controlURL: URL) {
        discoveredServers[id] = UPnPMediaServer(id: id, name: id, baseURL: controlURL, controlURL: controlURL)
        lastDiscoveryAt = Date()
        lastContactAt = lastDiscoveryAt
    }

    private static let contactFreshness: TimeInterval = 120

    private static func makeSession(_ base: @Sendable () -> URLSessionConfiguration) -> URLSession {
        let configuration = base()
        // Browse walks the whole container tree over this one session, so the
        // budget has to cover a full catalogue enumeration rather than a single
        // LAN request. Matches Subsonic / WebDAV / MediaServer.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.httpAdditionalHeaders = ["User-Agent": "Primuse/1.0"]
        return URLSession(configuration: configuration, delegate: SmartSSLDelegate(), delegateQueue: nil)
    }

    /// 只在出错的那次 Browse 用的还是当前会话时才换新的：别的 Browse 已经换过了，
    /// 再换一次会把它正在重试的请求也取消掉。
    private func resetCatalogSession(ifCurrent session: SourceRequestSession?) {
        guard let session, catalogSession === session else { return }
        session.invalidateAndCancel()
        catalogSession = SourceRequestSession(Self.makeSession(sessionConfiguration))
    }

    private func activeMediaSession() -> SourceRequestSession {
        if let mediaSession { return mediaSession }
        let session = SourceRequestSession(Self.makeSession(sessionConfiguration))
        mediaSession = session
        return session
    }

    private func activeCatalogSession() -> SourceRequestSession {
        if let catalogSession { return catalogSession }
        let session = SourceRequestSession(Self.makeSession(sessionConfiguration))
        catalogSession = session
        return session
    }

    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        if path == "/" {
            let servers = try await discoverServers(forceRefresh: false)
            return servers.map { server in
                RemoteFileItem(
                    name: server.name,
                    path: makeSelectionPath(
                        serverID: server.id,
                        objectID: "0",
                        breadcrumbs: [server.name]
                    ),
                    isDirectory: true,
                    size: 0,
                    modifiedDate: nil
                )
            }
        }

        let selection = try parseSelectionPath(path)
        var containers: [RemoteFileItem] = []
        var startIndex = 0
        let pageSize = 200
        var expectedTotal: Int?
        var seenPages: Set<String> = []

        while true {
            let page = try await browseChildren(
                serverID: selection.serverID,
                objectID: selection.objectID,
                startIndex: startIndex,
                requestedCount: pageSize
            )

            if try validateCatalogPage(
                page,
                startIndex: startIndex,
                pageSize: pageSize,
                expectedTotal: &expectedTotal,
                seenPages: &seenPages
            ) {
                break
            }

            for node in page.nodes where node.kind == .container {
                containers.append(
                    RemoteFileItem(
                        name: node.title,
                        path: makeSelectionPath(
                            serverID: selection.serverID,
                            objectID: node.objectID,
                            breadcrumbs: selection.breadcrumbs + [node.title]
                        ),
                        isDirectory: true,
                        size: 0,
                        modifiedDate: nil
                    )
                )
            }

            guard let nextStartIndex = nextStartIndex(
                currentStartIndex: startIndex,
                page: page,
                requestedCount: pageSize
            ) else {
                break
            }
            startIndex = nextStartIndex
        }

        return containers.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    func localURL(for path: String) async throws -> URL {
        let remoteURL = try playbackURL(for: path)

        let localURL = cacheDirectory.appendingPathComponent(cacheFileName(for: remoteURL))
        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }

        let (temporaryURL, response) = try await activeMediaSession().withSession {
            try await TrustedHTTPTransport.download(from: remoteURL, session: $0, timeout: 300)
        }
        do {
            try validate(response)
            if let http = response as? HTTPURLResponse {
                let handle = try FileHandle(forReadingFrom: temporaryURL)
                let prefix = try handle.read(upToCount: 64) ?? Data()
                try? handle.close()
                guard !httpMediaResponseLooksLikeErrorBody(http, data: prefix) else {
                    throw SourceError.connectionFailed("UPnP server returned a non-audio response")
                }
            }
            try? FileManager.default.removeItem(at: localURL)
            try FileManager.default.moveItem(at: temporaryURL, to: localURL)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
        return localURL
    }

    func streamingURL(for path: String) async throws -> URL? {
        try playbackURL(for: path)
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }

        let remoteURL = try playbackURL(for: path)
        var request = URLRequest(url: remoteURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let requestedBytes = Int(clamping: max(length, 0))
        let responseLimit = requestedBytes > Int.max - 64 * 1_024
            ? Int.max
            : max(PlainHTTPClient.defaultMaxBytes, requestedBytes + 64 * 1_024)
        let (data, response) = try await TrustedHTTPTransport.data(
            for: request,
            session: activeMediaSession(),
            maxBytes: responseLimit
        )
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid UPnP range response")
        }
        if (httpResponse.statusCode == 200 || httpResponse.statusCode == 206),
           httpMediaResponseLooksLikeErrorBody(httpResponse, data: data) {
            throw SourceError.connectionFailed("UPnP server returned a non-audio response")
        }

        switch httpResponse.statusCode {
        case 206:
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: httpResponse.value(forHTTPHeaderField: "Content-Range"),
                contentLength: httpResponse.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw SourceError.connectionFailed("Invalid UPnP Content-Range response")
            }
            return data
        case 200:
            guard HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) else {
                throw SourceError.connectionFailed("UPnP server ignored the byte Range request")
            }
            return data
        default:
            throw RemoteMediaHTTPError(
                service: "UPnP",
                statusCode: httpResponse.statusCode,
                retryAfter: RemoteMediaHTTPError.retryDelay(from: httpResponse)
            )
        }
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> {
        let localURL = try await localURL(for: path)
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let handle = try FileHandle(forReadingFrom: localURL)
                    defer { try? handle.close() }

                    while true {
                        let data = try autoreleasepool { try handle.read(upToCount: 64 * 1024) } ?? Data()
                        if data.isEmpty {
                            break
                        }
                        continuation.yield(data)
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private func playbackURL(for path: String) throws -> URL {
        guard let remoteURL = URL(string: path),
              let scheme = remoteURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw SourceError.fileNotFound(path)
        }
        return remoteURL
    }

    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> {
        let stream = try await scanSongs(from: path)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await scannedSong in stream {
                        continuation.yield(
                            RemoteFileItem(
                                name: scannedSong.displayName,
                                path: scannedSong.song.filePath,
                                isDirectory: false,
                                size: scannedSong.song.fileSize,
                                modifiedDate: scannedSong.song.lastModified
                            )
                        )
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let selection = try parseSelectionPath(path)

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let state = UPnPScanState()
                    let rootLocation = ConnectorLibraryFolderLocation(
                        rootStableID: "upnp:\(selection.serverID):container:\(selection.objectID)",
                        rootDisplayName: selection.breadcrumbs.last,
                        components: []
                    )
                    try await scanContainer(
                        serverID: selection.serverID,
                        objectID: selection.objectID,
                        rootLocation: rootLocation,
                        folderComponents: [],
                        state: state,
                        onObservation: { continuation.yield($0) }
                    )
                    for candidate in state.candidates.values.sorted(by: {
                        $0.scannedSong.song.id < $1.scannedSong.song.id
                    }) {
                        continuation.yield(candidate.scannedSong)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func scanContainer(
        serverID: String,
        objectID: String,
        rootLocation: ConnectorLibraryFolderLocation,
        folderComponents: [ConnectorLibraryFolderComponent],
        state: UPnPScanState,
        onObservation: @Sendable (ConnectorScannedSong) -> Void
    ) async throws {
        let containerKey = "\(serverID)\u{1F}\(objectID)"
        guard state.visitedContainers.insert(containerKey).inserted else { return }

        var startIndex = 0
        let pageSize = 200
        var expectedTotal: Int?
        var seenPages: Set<String> = []

        while true {
            try Task.checkCancellation()
            let page: BrowsePage
            do {
                // 这类源停下就得从头走：网络断一下，隔一会儿再问这一页，次数有限。
                page = try await ScanRequestRetryPolicy.asking(
                    pauses: ScanRequestRetryPolicy.pausesWithinWalk(hasReadSome: startIndex > 0 || state.visitedContainers.count > 1)
                ) {
                    try await browseChildren(serverID: serverID, objectID: objectID, startIndex: startIndex, requestedCount: pageSize)
                }
            } catch let unreadable as UPnPUnreadableBrowseResponse where !folderComponents.isEmpty {
                // 服务器答了、换新会话再取还是解析不了：跳过这个子目录接着往下扫，这一轮按目录漂移处理（只增不删，
                // 见 CatalogDriftReportingConnector），里面已入库的歌照旧留着。选中的根读不了照旧算这次扫描失败。
                catalogDriftInLastWalk = true
                plog("⚠️ UPnP skipped an unreadable container depth=\(folderComponents.count) start=\(startIndex) parser=\(unreadable.parser)")
                return
            }

            if try validateCatalogPage(
                page,
                startIndex: startIndex,
                pageSize: pageSize,
                expectedTotal: &expectedTotal,
                seenPages: &seenPages
            ) {
                break
            }

            var childContainers: [UPnPNode] = []
            for node in page.nodes {
                state.visitedNodeCount += 1
                guard state.visitedNodeCount <= Self.maximumCatalogNodes else {
                    throw SourceError.connectionFailed(PMString("error.catalog.pageOverflow"))
                }
                switch node.kind {
                case .container:
                    childContainers.append(node)
                case .item:
                    guard let song = buildSong(serverID: serverID, node: node) else {
                        continue
                    }
                    let scannedSong = ConnectorScannedSong(
                        song: song,
                        displayName: song.title,
                        titleMetadataInspected: false,
                        folderLocation: ConnectorLibraryFolderLocation(
                            rootStableID: rootLocation.rootStableID,
                            rootDisplayName: rootLocation.rootDisplayName,
                            components: folderComponents
                        )
                    )
                    if state.consider(
                        resourceURL: song.filePath,
                        candidate: UPnPScanCandidate(scannedSong: scannedSong, folderComponents: folderComponents)
                    ) {
                        onObservation(scannedSong)
                    }
                }
            }

            // Publish the validated page's direct songs before descending into
            // child containers. A server with a deep first branch otherwise
            // keeps usable root songs invisible until that subtree finishes.
            for child in childContainers {
                try Task.checkCancellation()
                try await scanContainer(
                    serverID: serverID,
                    objectID: child.objectID,
                    rootLocation: rootLocation,
                    folderComponents: folderComponents + [
                        ConnectorLibraryFolderComponent(
                            stableID: "container:\(child.objectID)",
                            displayName: child.title
                        ),
                    ],
                    state: state,
                    onObservation: onObservation
                )
            }

            guard let nextStartIndex = nextStartIndex(
                currentStartIndex: startIndex,
                page: page,
                requestedCount: pageSize
            ) else {
                break
            }
            startIndex = nextStartIndex
        }
    }

    private func buildSong(serverID: String, node: UPnPNode) -> Song? {
        guard node.kind == .item, let resourceURL = node.resourceURL else {
            return nil
        }

        let format = audioFormat(for: resourceURL, protocolInfo: node.protocolInfo)
        guard let format else {
            return nil
        }

        let songID = hash("\(sourceID):\(resourceURL.absoluteString)")
        let artistNames = node.artists
        let artist = artistNames.count > 1
            ? artistNames.joined(separator: "; ")
            : node.artist
        let artistID = artistNames.first.map { hash($0.lowercased()) }
            ?? artist.map { hash($0.lowercased()) }
        let albumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: node.albumArtist,
            trackArtistName: artist
        )
        let albumID: String? = if let albumArtist, let album = node.album {
            hash("\(albumArtist.lowercased()):\(album.lowercased())")
        } else {
            nil
        }

        return Song(
            id: songID,
            title: node.title,
            albumID: albumID,
            artistID: artistID,
            albumTitle: node.album,
            artistName: artist,
            sourceArtistNames: artistNames.isEmpty ? nil : artistNames,
            albumArtistName: albumArtist,
            trackNumber: node.trackNumber,
            discNumber: nil,
            duration: parseDuration(node.durationString),
            fileFormat: format,
            filePath: resourceURL.absoluteString,
            sourceID: sourceID,
            fileSize: Int64(node.size ?? 0),
            // DIDL-Lite `res@bitrate` is bytes per second; Song stores kbps.
            bitRate: node.bitrate.map { max(1, Int((Double($0) * 8 / 1_000).rounded())) },
            sampleRate: node.sampleRate,
            bitDepth: node.bitDepth,
            genre: nil,
            year: parseYear(node.dateString),
            lastModified: parseDate(node.dateString),
            dateAdded: Date(),
            coverArtFileName: node.albumArtURL?.absoluteString,
            lyricsFileName: nil
        )
    }

    private func browseChildren(
        serverID: String,
        objectID: String,
        startIndex: Int,
        requestedCount: Int
    ) async throws -> BrowsePage {
        var completedRetryAttempts = 0
        while true {
            var attemptSession: SourceRequestSession?
            do {
                let server = try await server(for: serverID)
                let request = makeBrowseRequest(
                    controlURL: server.controlURL,
                    objectID: objectID,
                    startIndex: startIndex,
                    requestedCount: requestedCount
                )

                let session = activeCatalogSession()
                attemptSession = session
                let (data, response) = try await TrustedHTTPTransport.data(for: request, session: session)
                try validateDirectoryResponse(response)
                let page: BrowsePage
                do {
                    let soapResult = try SOAPBrowseResponseParser.parse(data: data)
                    let nodes = try DIDLParser.parse(xmlString: soapResult.resultXML, baseURL: server.baseURL)
                    page = BrowsePage(nodes: nodes, numberReturned: soapResult.numberReturned, totalMatches: soapResult.totalMatches)
                } catch let unreadable as UPnPUnreadableBrowseResponse {
                    let underlying = unreadable.underlying as NSError
                    plog("⚠️ UPnP browse response unreadable parser=\(unreadable.parser) object=\(LogRedactionPolicy.digest(objectID)) start=\(startIndex) bytes=\(data.count) line=\(unreadable.line) column=\(unreadable.column) error=\(underlying.domain) \(underlying.code)")
                    throw unreadable
                }
                lastContactAt = Date()
                return page
            } catch {
                let replaced = attemptSession != nil && catalogSession != nil && attemptSession !== catalogSession
                let retriableReset = replaced && !Task.isCancelled && error is CancellationError
                if !retriableReset && OperationCancellationPolicy.isCancellation(error) { throw CancellationError() }
                let transportError = error as NSError
                // 本任务没被取消却收到 -999：用的会话被别处作废了，换新会话再取。回包解析
                // 不了（半截、夹了非法字符）也再取一次。都占同一份重试额度。
                let retryable = retriableReset || RemoteDirectoryTransportErrorPolicy.isRetryable(error)
                    || (transportError.domain == NSURLErrorDomain && transportError.code == NSURLErrorCancelled)
                    || error is UPnPUnreadableBrowseResponse
                let outcome: RemoteDirectoryListingOutcome = retryable ? .retryableFailure : .permanentFailure
                switch RemoteDirectoryRecoveryPolicy.decision(
                    outcome: outcome,
                    completedRetryAttempts: completedRetryAttempts,
                    emptyNeedsFreshConfirmation: false
                ) {
                case .retryFreshConnection:
                    completedRetryAttempts += 1
                    resetCatalogSession(ifCurrent: attemptSession)
                case .accept:
                    assertionFailure("A browse error cannot be accepted")
                    throw error
                case .fail:
                    if outcome == .retryableFailure {
                        resetCatalogSession(ifCurrent: attemptSession)
                        lastContactAt = nil
                    }
                    throw error
                }
            }
        }
    }

    private func nextStartIndex(
        currentStartIndex: Int,
        page: BrowsePage,
        requestedCount: Int
    ) -> Int? {
        let returnedCount = max(page.numberReturned, page.nodes.count)
        guard page.nodes.isEmpty == false, returnedCount > 0 else {
            return nil
        }

        let (nextStartIndex, overflow) = currentStartIndex.addingReportingOverflow(returnedCount)
        guard !overflow, nextStartIndex > currentStartIndex else { return nil }
        if page.totalMatches > 0 {
            return nextStartIndex < page.totalMatches ? nextStartIndex : nil
        }

        return returnedCount >= requestedCount ? nextStartIndex : nil
    }

    private func validateCatalogPage(
        _ page: BrowsePage,
        startIndex: Int,
        pageSize: Int,
        expectedTotal: inout Int?,
        seenPages: inout Set<String>
    ) throws -> Bool {
        guard page.nodes.count <= pageSize,
              page.numberReturned >= 0,
              page.numberReturned <= pageSize,
              page.totalMatches >= 0 else {
            throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
        }
        // A server still indexing moves the count and the rows under the
        // walk. Keep what was read; the scan then only adds and updates.
        if page.totalMatches > 0 {
            if let expectedTotal, expectedTotal != page.totalMatches {
                catalogDriftInLastWalk = true
            }
            expectedTotal = page.totalMatches
            if startIndex > page.totalMatches
                || (page.nodes.isEmpty && startIndex < page.totalMatches) {
                catalogDriftInLastWalk = true
            }
        }
        guard page.nodes.isEmpty || seenPages.insert(Self.catalogPageSignature(page.nodes)).inserted else {
            // The same page again: the offset is not moving, so stop here.
            catalogDriftInLastWalk = true
            return true
        }
        return false
    }

    private static func catalogPageSignature(_ nodes: [UPnPNode]) -> String {
        let identifiers = nodes.map { node in
            "\(node.kind == .container ? "c" : "i"):\(node.objectID):\(node.resourceURL?.absoluteString ?? "")"
        }
        return SHA256.hash(data: Data(identifiers.joined(separator: "\u{1E}").utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func server(for serverID: String) async throws -> UPnPMediaServer {
        if let server = discoveredServers[serverID] {
            return server
        }

        _ = try await discoverServers(forceRefresh: true)
        if let server = discoveredServers[serverID] {
            return server
        }

        throw SourceError.connectionFailed("UPnP media server is offline")
    }

    private func discoverServers(forceRefresh: Bool) async throws -> [UPnPMediaServer] {
        if forceRefresh == false,
           let lastDiscoveryAt,
           Date().timeIntervalSince(lastDiscoveryAt) < 120,
           discoveredServers.isEmpty == false {
            return discoveredServers.values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        }

        let responses = try await discoverSSDPResponsesWithRecovery()
        var servers: [String: UPnPMediaServer] = [:]
        let localInterfaceHosts = Set(
            SSDPNetworkInterfaces.activeIPv4MulticastInterfaces().map(\.addressString)
        )

        for response in responses {
            guard let location = response.location,
                  SSDPLocationPolicy.isUsable(
                      location: location,
                      responseHost: response.responseHost,
                      localInterfaceHosts: localInterfaceHosts
                  ) else {
                continue
            }

            do {
                let server = try await fetchServer(at: location)
                servers[server.id] = server
            } catch {
                continue
            }
        }

        guard servers.isEmpty == false else {
            throw SourceError.connectionFailed("No UPnP media servers found")
        }

        // 合并而不是整表替换：正在扫的服务器错过一轮 SSDP 应答，不该从表里掉出去，
        // 让下一页 Browse 又去重新发现。同一台（UDN 相同）换了地址的，用新发现的那份。
        discoveredServers.merge(servers) { _, rediscovered in rediscovered }
        lastDiscoveryAt = Date()
        lastContactAt = lastDiscoveryAt
        return servers.values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    private func fetchServer(at location: URL) async throws -> UPnPMediaServer {
        var completedRetryAttempts = 0
        while true {
            // 设备描述每次都用自己的会话：局域网里哪台设备慢或连不上，作废的只是这一个，
            // 不会把正在跑的 Browse（扫描）一起取消掉。
            let session = Self.makeSession(sessionConfiguration)
            defer { session.finishTasksAndInvalidate() }
            do {
                let (data, response) = try await TrustedHTTPTransport.data(from: location, session: session)
                try validateDirectoryResponse(response)

                let description = try UPnPDeviceDescriptionParser.parse(data: data, location: location)
                guard let contentDirectory = description.services.first(where: {
                    $0.serviceType.contains("ContentDirectory")
                }) else {
                    throw SourceError.connectionFailed(
                        "UPnP server does not expose ContentDirectory"
                    )
                }

                let serverID = description.udn.isEmpty == false
                    ? description.udn
                    : location.absoluteString
                return UPnPMediaServer(
                    id: serverID,
                    name: description.friendlyName.isEmpty
                        ? (location.host ?? "UPnP Server")
                        : description.friendlyName,
                    baseURL: description.baseURL ?? location.deletingLastPathComponent(),
                    controlURL: contentDirectory.controlURL
                )
            } catch {
                if OperationCancellationPolicy.isCancellation(error) {
                    throw CancellationError()
                }
                let outcome: RemoteDirectoryListingOutcome = RemoteDirectoryTransportErrorPolicy
                    .isRetryable(error) ? .retryableFailure : .permanentFailure
                switch RemoteDirectoryRecoveryPolicy.decision(
                    outcome: outcome,
                    completedRetryAttempts: completedRetryAttempts,
                    emptyNeedsFreshConfirmation: false
                ) {
                case .retryFreshConnection:
                    completedRetryAttempts += 1
                case .accept:
                    assertionFailure("A device-description error cannot be accepted")
                    throw error
                case .fail:
                    throw error
                }
            }
        }
    }

    private func validateDirectoryResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid UPnP directory response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw RemoteDirectoryHTTPStatusError(
                service: "UPnP",
                statusCode: http.statusCode
            )
        }
    }

    private func discoverSSDPResponsesWithRecovery() async throws -> [SSDPDiscoveryResponse] {
        var completedRetryAttempts = 0
        while true {
            do {
                try Task.checkCancellation()
                let responses = try await discoverSSDPResponses()
                try Task.checkCancellation()
                let outcome: RemoteDirectoryListingOutcome = responses.isEmpty
                    ? .empty
                    : .populated
                switch RemoteDirectoryRecoveryPolicy.decision(
                    outcome: outcome,
                    completedRetryAttempts: completedRetryAttempts,
                    emptyNeedsFreshConfirmation: true
                ) {
                case .accept:
                    return responses
                case .retryFreshConnection:
                    completedRetryAttempts += 1
                case .fail:
                    return responses
                }
            } catch {
                if OperationCancellationPolicy.isCancellation(error) {
                    throw CancellationError()
                }
                switch RemoteDirectoryRecoveryPolicy.decision(
                    outcome: .retryableFailure,
                    completedRetryAttempts: completedRetryAttempts,
                    emptyNeedsFreshConfirmation: false
                ) {
                case .retryFreshConnection:
                    completedRetryAttempts += 1
                case .accept:
                    assertionFailure("A discovery error cannot be accepted")
                    throw error
                case .fail:
                    throw error
                }
            }
        }
    }

    private func makeBrowseRequest(
        controlURL: URL,
        objectID: String,
        startIndex: Int,
        requestedCount: Int
    ) -> URLRequest {
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
              <ObjectID>\(escapeXML(objectID))</ObjectID>
              <BrowseFlag>BrowseDirectChildren</BrowseFlag>
              <Filter>*</Filter>
              <StartingIndex>\(startIndex)</StartingIndex>
              <RequestedCount>\(requestedCount)</RequestedCount>
              <SortCriteria></SortCriteria>
            </u:Browse>
          </s:Body>
        </s:Envelope>
        """

        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.httpBody = Data(envelope.utf8)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPACTION")
        return request
    }

    private func validate(_ response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid server response")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw SourceError.connectionFailed("HTTP \(httpResponse.statusCode)")
        }
    }

    private func makeSelectionPath(
        serverID: String,
        objectID: String,
        breadcrumbs: [String]
    ) -> String {
        let displayPath = "/" + breadcrumbs.map(sanitizePathComponent).joined(separator: "/")
        return "upnp::\(encodeToken(serverID))::\(encodeToken(objectID))::\(displayPath)"
    }

    private func parseSelectionPath(_ path: String) throws -> SelectionPath {
        guard path.hasPrefix("upnp::") else {
            throw SourceError.pathNotFound(path)
        }

        let payload = String(path.dropFirst("upnp::".count))
        guard let firstSeparator = payload.range(of: "::"),
              let secondSeparator = payload[firstSeparator.upperBound...].range(of: "::") else {
            throw SourceError.pathNotFound(path)
        }

        let serverToken = String(payload[..<firstSeparator.lowerBound])
        let objectToken = String(payload[firstSeparator.upperBound..<secondSeparator.lowerBound])
        let displayPath = String(payload[secondSeparator.upperBound...])

        let breadcrumbs = displayPath
            .split(separator: "/")
            .map { unsanitizePathComponent(String($0)) }

        guard let serverID = decodeToken(serverToken),
              let objectID = decodeToken(objectToken) else {
            throw SourceError.pathNotFound(path)
        }

        return SelectionPath(
            serverID: serverID,
            objectID: objectID,
            breadcrumbs: breadcrumbs
        )
    }

    private func sanitizePathComponent(_ value: String) -> String {
        value
            .replacingOccurrences(of: "/", with: "∕")
            .replacingOccurrences(of: ":", with: "꞉")
    }

    private func unsanitizePathComponent(_ value: String) -> String {
        value
            .replacingOccurrences(of: "∕", with: "/")
            .replacingOccurrences(of: "꞉", with: ":")
    }

    private func encodeToken(_ value: String) -> String {
        Data(value.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func decodeToken(_ value: String) -> String? {
        var base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        let padding = base64.count % 4
        if padding != 0 {
            base64 += String(repeating: "=", count: 4 - padding)
        }

        guard let data = Data(base64Encoded: base64) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func cacheFileName(for url: URL) -> String {
        CacheFileNamePolicy.make(
            path: url.absoluteString,
            preferredExtension: url.pathExtension.isEmpty ? "bin" : url.pathExtension
        )
    }

    private func hash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func parseDuration(_ value: String?) -> TimeInterval {
        guard let value, value.isEmpty == false else { return 0 }

        let parts = value.split(separator: ":")
        guard parts.count >= 2 else { return 0 }

        var multiplier: Double = 1
        var total: Double = 0
        for part in parts.reversed() {
            total += (Double(String(part)) ?? 0) * multiplier
            multiplier *= 60
        }
        return total
    }

    private func parseYear(_ value: String?) -> Int? {
        guard let value else { return nil }

        let yearPrefix = value.prefix(4)
        return Int(String(yearPrefix))
    }

    private func parseDate(_ value: String?) -> Date? {
        guard let value, value.isEmpty == false else { return nil }

        let isoParser = ISO8601DateFormatter()
        if let date = isoParser.date(from: value) {
            return date
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.date(from: value)
    }

    private func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private nonisolated func discoverSSDPResponses() async throws -> [SSDPDiscoveryResponse] {
        // POSIX poll/recv must not run on a Swift Concurrency cooperative thread.
        // Keep the fixed discovery window on a dedicated background queue and suspend
        // the caller until all interface sockets have been drained.
        try await withCheckedThrowingContinuation { continuation in
            ssdpDiscoveryQueue.async {
                do {
                    let responses = try Self.performSSDPDiscovery()
                    continuation.resume(returning: responses)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func performSSDPDiscovery() throws -> [SSDPDiscoveryResponse] {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = in_port_t(1900).bigEndian
        target.sin_addr = in_addr(s_addr: inet_addr("239.255.255.250"))

        var sockets: [Int32] = []
        defer {
            for socketFD in sockets {
                Darwin.close(socketFD)
            }
        }

        var didSendDiscovery = false
        for interface in SSDPNetworkInterfaces.discoveryCandidates() {
            guard let socketFD = makeSSDPDiscoverySocket(for: interface) else {
                continue
            }

            var didSendOnInterface = false
            for searchTarget in upnpSSDPSearchTargets {
                let request = [
                    "M-SEARCH * HTTP/1.1",
                    "HOST: 239.255.255.250:1900",
                    "MAN: \"ssdp:discover\"",
                    "MX: 2",
                    "ST: \(searchTarget)",
                    "USER-AGENT: Primuse/1.0 UPnP/1.1",
                    "",
                    "",
                ].joined(separator: "\r\n")

                let sendResult = request.withCString { pointer in
                    withUnsafePointer(to: &target) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(
                                socketFD,
                                pointer,
                                strlen(pointer),
                                0,
                                $0,
                                socklen_t(MemoryLayout<sockaddr_in>.size)
                            )
                        }
                    }
                }
                didSendOnInterface = didSendOnInterface || sendResult >= 0
            }

            if didSendOnInterface {
                sockets.append(socketFD)
                didSendDiscovery = true
            } else {
                Darwin.close(socketFD)
            }
        }
        guard didSendDiscovery, sockets.isEmpty == false else {
            throw SourceError.connectionFailed("Unable to send SSDP discovery")
        }

        var pollDescriptors = sockets.map {
            pollfd(fd: $0, events: Int16(POLLIN), revents: 0)
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        var responses: [String: SSDPDiscoveryResponse] = [:]
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            let remainingMilliseconds = Int32(
                min((deadline - now + 999_999) / 1_000_000, UInt64(Int32.max))
            )
            let readyCount = pollDescriptors.withUnsafeMutableBufferPointer { descriptors in
                Darwin.poll(
                    descriptors.baseAddress,
                    nfds_t(descriptors.count),
                    remainingMilliseconds
                )
            }
            if readyCount == 0 {
                break
            }
            if readyCount < 0 {
                if errno == EINTR { continue }
                throw SourceError.connectionFailed("Unable to receive SSDP discovery")
            }

            for index in pollDescriptors.indices {
                guard pollDescriptors[index].revents & Int16(POLLIN) != 0 else {
                    continue
                }
                pollDescriptors[index].revents = 0
                receiveSSDPResponses(
                    from: pollDescriptors[index].fd,
                    into: &responses
                )
            }
        }

        return Array(responses.values)
    }

    private nonisolated static func makeSSDPDiscoverySocket(
        for interface: SSDPIPv4Interface
    ) -> Int32? {
        let socketFD = socket(AF_INET, Int32(SOCK_DGRAM), IPPROTO_UDP)
        guard socketFD >= 0 else { return nil }

        var reuse: Int32 = 1
        _ = setsockopt(
            socketFD,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuse,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var bindAddress = sockaddr_in()
        bindAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddress.sin_family = sa_family_t(AF_INET)
        bindAddress.sin_port = in_port_t(0).bigEndian
        bindAddress.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bindResult = withUnsafePointer(to: &bindAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(socketFD)
            return nil
        }

        if interface.address != INADDR_ANY {
            var outboundAddress = in_addr(s_addr: interface.address)
            let interfaceResult = setsockopt(
                socketFD,
                IPPROTO_IP,
                IP_MULTICAST_IF,
                &outboundAddress,
                socklen_t(MemoryLayout<in_addr>.size)
            )
            guard interfaceResult == 0 else {
                Darwin.close(socketFD)
                return nil
            }
        }

        return socketFD
    }

    private nonisolated static func receiveSSDPResponses(
        from socketFD: Int32,
        into responses: inout [String: SSDPDiscoveryResponse]
    ) {
        while true {
            let bufferSize = 8192
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            var sourceAddress = sockaddr_in()
            var sourceAddressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let byteCount = buffer.withUnsafeMutableBufferPointer { rawBuffer in
                withUnsafeMutablePointer(to: &sourceAddress) { sourcePointer in
                    sourcePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(
                            socketFD,
                            rawBuffer.baseAddress,
                            bufferSize,
                            MSG_DONTWAIT,
                            $0,
                            &sourceAddressLength
                        )
                    }
                }
            }
            guard byteCount > 0 else { return }

            guard let text = String(bytes: buffer.prefix(Int(byteCount)), encoding: .utf8) else {
                continue
            }

            let response = SSDPDiscoveryResponse(
                text: text,
                responseHost: ipString(from: sourceAddress.sin_addr)
            )
            let key = response.location?.absoluteString ?? response.usn
            if !key.isEmpty {
                responses[key] = response
            }
        }
    }

    private nonisolated static func ipString(from address: in_addr) -> String {
        var copy = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &copy, &buffer, socklen_t(buffer.count)) != nil else {
            return ""
        }
        return buffer.withUnsafeBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else { return "" }
            return String(cString: baseAddress)
        }
    }
}

private let upnpSSDPSearchTargets = [
    "urn:schemas-upnp-org:device:MediaServer:1",
    "urn:schemas-upnp-org:service:ContentDirectory:1",
    "upnp:rootdevice",
    "ssdp:all",
]

private let ssdpDiscoveryQueue = DispatchQueue(
    label: "com.primuse.upnp.ssdp-discovery",
    qos: .utility
)

private func resolveUPnPURL(_ value: String, relativeTo baseURL: URL) -> URL? {
    guard value.isEmpty == false else { return nil }
    if let absolute = URL(string: value), absolute.scheme != nil { return absolute }
    return URL(string: value, relativeTo: baseURL)?.absoluteURL
}

private func audioFormat(for url: URL, protocolInfo: String?) -> AudioFormat? {
    let ext = url.pathExtension.lowercased()
    return AudioFormat.from(fileExtension: ext) ?? audioFormat(fromProtocolInfo: protocolInfo)
}

private func audioFormat(fromProtocolInfo protocolInfo: String?) -> AudioFormat? {
    guard let protocolInfo, protocolInfo.isEmpty == false else { return nil }

    let parts = protocolInfo.split(separator: ":", omittingEmptySubsequences: false)
    let mimeCandidate = parts.count >= 3 ? String(parts[2]) : protocolInfo

    let mimeType = mimeCandidate
        .split(separator: ";", maxSplits: 1)
        .first
        .map(String.init)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()

    switch mimeType {
    case "audio/flac", "audio/x-flac", "application/flac": return .flac
    case "audio/alac", "audio/x-alac": return .alac
    case "audio/x-wav", "audio/wav", "audio/wave", "audio/vnd.wave": return .wav
    case "audio/aiff", "audio/x-aiff": return .aiff
    case "audio/aac", "audio/aacp", "audio/mp4a-latm": return .aac
    case "audio/mp4", "audio/x-m4a", "audio/m4a": return .m4a
    case "audio/ogg", "application/ogg": return .ogg
    case "audio/opus": return .opus
    case "audio/x-ms-wma": return .wma
    case "audio/mpeg", "audio/mp3", "audio/x-mpeg", "audio/mpeg3": return .mp3
    case "audio/x-ape", "audio/ape", "audio/x-monkeys-audio": return .ape
    case "audio/x-wavpack", "audio/wavpack": return .wv
    case "audio/x-dsf", "audio/dsf": return .dsf
    case "audio/x-dff", "audio/dff": return .dff
    default: return nil
    }
}

enum UPnPCanonicalFolderPlacementPolicy {
    static func prefers(
        candidate: [ConnectorLibraryFolderComponent],
        over existing: [ConnectorLibraryFolderComponent]
    ) -> Bool {
        if candidate.count != existing.count {
            return candidate.count > existing.count
        }
        let candidateIdentity = identity(candidate)
        let existingIdentity = identity(existing)
        if candidateIdentity != existingIdentity {
            return candidateIdentity < existingIdentity
        }
        return displayIdentity(candidate) < displayIdentity(existing)
    }

    private static func identity(_ components: [ConnectorLibraryFolderComponent]) -> String {
        components.map(\.stableID).joined(separator: "\u{1F}")
    }

    private static func displayIdentity(_ components: [ConnectorLibraryFolderComponent]) -> String {
        components.map(\.displayName).joined(separator: "\u{1F}")
    }
}

private struct UPnPScanCandidate: Sendable {
    let scannedSong: ConnectorScannedSong
    let folderComponents: [ConnectorLibraryFolderComponent]
}

private final class UPnPScanState: @unchecked Sendable {
    var visitedContainers: Set<String> = []
    var candidates: [String: UPnPScanCandidate] = [:]
    var visitedNodeCount = 0

    @discardableResult
    func consider(resourceURL: String, candidate: UPnPScanCandidate) -> Bool {
        if let existing = candidates[resourceURL],
           !UPnPCanonicalFolderPlacementPolicy.prefers(
               candidate: candidate.folderComponents,
               over: existing.folderComponents
           ) {
            return false
        }
        candidates[resourceURL] = candidate
        return true
    }
}

private struct BrowsePage: Sendable {
    let nodes: [UPnPNode]
    let numberReturned: Int
    let totalMatches: Int
}

private struct SelectionPath: Sendable {
    let serverID: String
    let objectID: String
    let breadcrumbs: [String]
}

private struct SSDPDiscoveryResponse: Sendable {
    let location: URL?
    let usn: String
    let responseHost: String

    init(text: String, responseHost: String) {
        var headers: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let rawLine = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = rawLine.firstIndex(of: ":") else {
                continue
            }

            let key = rawLine[..<separator].uppercased()
            let value = rawLine[rawLine.index(after: separator)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            headers[key] = value
        }

        self.location = headers["LOCATION"].flatMap(URL.init(string:))
        self.usn = headers["USN"] ?? ""
        self.responseHost = responseHost
    }
}

private struct UPnPMediaServer: Sendable {
    let id: String
    let name: String
    let baseURL: URL
    let controlURL: URL
}

private struct UPnPDeviceDescription: Sendable {
    struct Service: Sendable {
        let serviceType: String
        let controlURL: URL
    }

    let friendlyName: String
    let udn: String
    let baseURL: URL?
    let services: [Service]
}

private enum UPnPNodeKind: Sendable {
    case container
    case item
}

private struct UPnPNode: Sendable {
    let kind: UPnPNodeKind
    let objectID: String
    let title: String
    let className: String?
    let artist: String?
    let artists: [String]
    let albumArtist: String?
    let album: String?
    let resourceURL: URL?
    let albumArtURL: URL?
    let durationString: String?
    let protocolInfo: String?
    let dateString: String?
    let trackNumber: Int?
    let size: UInt64?
    let bitrate: Int?
    let sampleRate: Int?
    let bitDepth: Int?
}

private struct UPnPResource: Sendable {
    let url: URL
    let protocolInfo: String?
    let durationString: String?
    let size: UInt64?
    let bitrate: Int?
    let sampleRate: Int?
    let bitDepth: Int?
}

private enum SOAPBrowseResponseParser {
    static func parse(data: Data) throws -> (resultXML: String, numberReturned: Int, totalMatches: Int) {
        let parserDelegate = SOAPBrowseResponseParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = parserDelegate

        guard parser.parse(), parserDelegate.hasCompleteBrowseEnvelope else {
            throw parserDelegate.firstError ?? UPnPUnreadableBrowseResponse(
                "SOAP", at: parser,
                underlying: parser.parserError ?? SourceError.connectionFailed("Invalid UPnP browse response")
            )
        }

        return (
            resultXML: parserDelegate.resultXML,
            numberReturned: parserDelegate.numberReturned,
            totalMatches: parserDelegate.totalMatches
        )
    }
}

/// 服务器答了，但这一页 Browse 回包解析不了。记下哪个解析器、停在第几行第几列，以及它报的
/// 第一个错：libxml2 先报真正的错，NSXMLParser 随后补一个 111（用户中止）把它盖住。
private struct UPnPUnreadableBrowseResponse: LocalizedError {
    let parser: String
    let line: Int
    let column: Int
    let underlying: any Error

    init(_ parser: String, at xmlParser: XMLParser, underlying: any Error) {
        self.parser = parser
        self.line = xmlParser.lineNumber
        self.column = xmlParser.columnNumber
        self.underlying = underlying
    }

    var errorDescription: String? {
        String(format: String(localized: "error_connection_failed %@"), "UPnP: \(String(localized: "source_diag_advice_invalid_response"))")
    }
}

private final class SOAPBrowseResponseParserDelegate: NSObject, XMLParserDelegate {
    private var currentText = ""

    var resultXML = ""
    var numberReturned = 0
    var totalMatches = 0
    private(set) var firstError: UPnPUnreadableBrowseResponse?
    private var sawResult = false
    private var sawNumberReturned = false
    private var sawTotalMatches = false
    private var scalarValuesAreValid = true

    var hasCompleteBrowseEnvelope: Bool {
        sawResult && !resultXML.isEmpty
            && sawNumberReturned && sawTotalMatches
            && scalarValuesAreValid
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    // 有的服务器把 <Result> 里的 DIDL-Lite 包在 CDATA 里而不是转义。
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        currentText += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
        if firstError == nil {
            firstError = UPnPUnreadableBrowseResponse("SOAP", at: parser, underlying: parseError)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "Result":
            sawResult = true
            resultXML = text
        case "NumberReturned":
            sawNumberReturned = true
            if let value = Int(text), value >= 0 {
                numberReturned = value
            } else {
                scalarValuesAreValid = false
            }
        case "TotalMatches":
            sawTotalMatches = true
            if let value = Int(text), value >= 0 {
                totalMatches = value
            } else {
                scalarValuesAreValid = false
            }
        default:
            break
        }
        currentText = ""
    }
}

private enum DIDLParser {
    static func parse(xmlString: String, baseURL: URL) throws -> [UPnPNode] {
        let delegate = DIDLParserDelegate(baseURL: baseURL)
        let parser = XMLParser(data: Data(xmlString.utf8))
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate

        guard parser.parse(), delegate.sawDIDLLiteRoot else {
            throw delegate.firstError ?? UPnPUnreadableBrowseResponse(
                "DIDL", at: parser,
                underlying: parser.parserError ?? SourceError.connectionFailed("Invalid DIDL-Lite response")
            )
        }

        return delegate.nodes
    }
}

private final class DIDLParserDelegate: NSObject, XMLParserDelegate {
    private struct Builder {
        var kind: UPnPNodeKind
        var objectID: String
        var title: String = ""
        var className: String?
        var artist: String?
        var artists: [String] = []
        var albumArtist: String?
        var album: String?
        var albumArtURL: URL?
        var dateString: String?
        var trackNumber: Int?
        var resources: [UPnPResource] = []
    }

    private struct ResourceBuilder {
        var protocolInfo: String?
        var durationString: String?
        var size: UInt64?
        var bitrate: Int?
        var sampleRate: Int?
        var bitDepth: Int?
    }

    private let baseURL: URL
    private var currentText = ""
    private var currentNode: Builder?
    private var currentResource: ResourceBuilder?
    private var currentArtistRole: String?
    private var depth = 0

    private(set) var nodes: [UPnPNode] = []
    private(set) var sawDIDLLiteRoot = false
    private(set) var firstError: UPnPUnreadableBrowseResponse?

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if depth == 0, elementName == "DIDL-Lite" {
            sawDIDLLiteRoot = true
        }
        depth += 1
        currentText = ""

        switch elementName {
        case "container":
            currentNode = Builder(
                kind: .container,
                objectID: attributeDict["id"] ?? UUID().uuidString
            )
        case "item":
            currentNode = Builder(
                kind: .item,
                objectID: attributeDict["id"] ?? UUID().uuidString
            )
        case "res":
            currentResource = ResourceBuilder(
                protocolInfo: attributeDict["protocolInfo"],
                durationString: attributeDict["duration"],
                size: attributeDict["size"].flatMap(UInt64.init),
                bitrate: attributeDict["bitrate"].flatMap(Int.init),
                sampleRate: attributeDict["sampleFrequency"].flatMap(Int.init),
                bitDepth: attributeDict["bitsPerSample"].flatMap(Int.init)
            )
        case "artist":
            currentArtistRole = attributeDict["role"]
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        currentText += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
        if firstError == nil {
            firstError = UPnPUnreadableBrowseResponse("DIDL", at: parser, underlying: parseError)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        defer { depth = max(0, depth - 1) }
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var node = currentNode else {
            currentText = ""
            return
        }

        switch elementName {
        case "title":
            if node.title.isEmpty {
                node.title = text
            }
        case "class":
            node.className = text
        case "artist":
            let normalizedRole = currentArtistRole?
                .replacingOccurrences(of: " ", with: "")
                .lowercased()
            if normalizedRole == "albumartist", text.isEmpty == false {
                node.albumArtist = text
            } else if text.isEmpty == false {
                if !node.artists.contains(where: {
                    $0.caseInsensitiveCompare(text) == .orderedSame
                }) {
                    node.artists.append(text)
                }
                node.artist = node.artist ?? text
            }
            currentArtistRole = nil
        case "creator":
            if node.artist == nil, text.isEmpty == false {
                node.artist = text
                node.artists = [text]
            }
        case "album":
            node.album = text
        case "albumArtURI":
            if node.albumArtURL == nil, let url = resolveUPnPURL(text, relativeTo: baseURL) {
                node.albumArtURL = url
            }
        case "originalTrackNumber":
            node.trackNumber = Int(text)
        case "date":
            node.dateString = text
        case "res":
            if let currentResource, let url = resolveUPnPURL(text, relativeTo: baseURL) {
                node.resources.append(
                    UPnPResource(
                        url: url,
                        protocolInfo: currentResource.protocolInfo,
                        durationString: currentResource.durationString,
                        size: currentResource.size,
                        bitrate: currentResource.bitrate,
                        sampleRate: currentResource.sampleRate,
                        bitDepth: currentResource.bitDepth
                    )
                )
            }
            currentResource = nil
        case "container", "item":
            if node.title.isEmpty {
                node.title = String(localized: "upnp_unknown_item")
            }
            let selectedResource = selectBestResource(from: node.resources)
            nodes.append(
                UPnPNode(
                    kind: node.kind,
                    objectID: node.objectID,
                    title: node.title,
                    className: node.className,
                    artist: node.artist,
                    artists: node.artists,
                    albumArtist: node.albumArtist,
                    album: node.album,
                    resourceURL: selectedResource?.url,
                    albumArtURL: node.albumArtURL,
                    durationString: selectedResource?.durationString,
                    protocolInfo: selectedResource?.protocolInfo,
                    dateString: node.dateString,
                    trackNumber: node.trackNumber,
                    size: selectedResource?.size,
                    bitrate: selectedResource?.bitrate,
                    sampleRate: selectedResource?.sampleRate,
                    bitDepth: selectedResource?.bitDepth
                )
            )
            currentNode = nil
        default:
            break
        }

        currentNode = node
        if elementName == "container" || elementName == "item" {
            currentNode = nil
        }
        currentText = ""
    }

    private func selectBestResource(from resources: [UPnPResource]) -> UPnPResource? {
        let playableResources = resources.filter {
            audioFormat(for: $0.url, protocolInfo: $0.protocolInfo) != nil
        }
        let candidates = playableResources.isEmpty ? resources : playableResources

        return candidates.first {
            let scheme = $0.url.scheme?.lowercased()
            return scheme == "http" || scheme == "https"
        } ?? candidates.first
    }
}

private enum UPnPDeviceDescriptionParser {
    static func parse(data: Data, location: URL) throws -> UPnPDeviceDescription {
        let delegate = UPnPDeviceDescriptionParserDelegate(location: location)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate

        guard parser.parse() else {
            throw parser.parserError ?? SourceError.connectionFailed("Invalid UPnP device description")
        }

        return UPnPDeviceDescription(
            friendlyName: delegate.friendlyName,
            udn: delegate.udn,
            baseURL: delegate.baseURL,
            services: delegate.services
        )
    }
}

private final class UPnPDeviceDescriptionParserDelegate: NSObject, XMLParserDelegate {
    private struct ServiceBuilder {
        var serviceType: String = ""
        var controlURL: String = ""
    }

    private let location: URL
    private var currentText = ""
    private var currentService: ServiceBuilder?

    private(set) var friendlyName = ""
    private(set) var udn = ""
    private(set) var baseURL: URL?
    private(set) var services: [UPnPDeviceDescription.Service] = []

    init(location: URL) {
        self.location = location
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        if elementName == "service" {
            currentService = ServiceBuilder()
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "URLBase":
            if baseURL == nil, let url = URL(string: text) {
                baseURL = url
            }
        case "friendlyName":
            if currentService == nil, friendlyName.isEmpty {
                friendlyName = text
            }
        case "UDN":
            if currentService == nil, udn.isEmpty {
                udn = text
            }
        case "serviceType":
            currentService?.serviceType = text
        case "controlURL":
            currentService?.controlURL = text
        case "service":
            if let service = currentService,
               let controlURL = resolveUPnPURL(
                   service.controlURL,
                   relativeTo: baseURL ?? location.deletingLastPathComponent()
               ) {
                services.append(
                    UPnPDeviceDescription.Service(
                        serviceType: service.serviceType,
                        controlURL: controlURL
                    )
                )
            }
            currentService = nil
        default:
            break
        }
        currentText = ""
    }
}

extension UPnPSource: CatalogDriftReportingConnector {
    func takeCatalogDriftObservation() -> Bool {
        defer { catalogDriftInLastWalk = false }
        return catalogDriftInLastWalk
    }
}
