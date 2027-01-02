import Darwin
import Foundation
import PrimuseKit

extension SourceManager {
    func isReadOnlySource(id sourceID: String) async -> Bool {
        guard let source = await source(withID: sourceID) else { return false }
        return SourceWriteProtectionPolicy.isBlocked(source)
    }

    func readOnlySourceIDs() async -> Set<String> {
        let sources = (try? await sourcesProvider()) ?? []
        return Set(sources.lazy.filter(\.isReadOnly).map(\.id))
    }

    nonisolated static func readOnlyDeletionResult(for song: Song) -> SongFileDeletionResult {
        var result = SongFileDeletionResult()
        result.failedPaths.append(.init(path: song.filePath, error: SourceFileMutationError.readOnly))
        result.refusalScope = .source
        return result
    }

    /// 删一首;它的文件夹或整个源已经拒绝过的,不再去试。
    nonisolated static func deleteUnlessRefused(
        _ song: Song, connector: any MusicSourceConnector, deleteSidecars: Bool, refusals: inout SourceDeletionRefusals
    ) async -> SongFileDeletionOutcome {
        if let refused = refusals.outcome(for: song) { return refused }
        let result = await performSourceFileDeletion(
            for: song, connector: connector, deleteSidecars: deleteSidecars, connectFirst: false
        )
        refusals.note(result, for: song)
        return SongFileDeletionOutcome(song: song, result: result)
    }

    func writeScrapedMetadataToMediaServer(
        original: Song,
        updated: Song,
        coverData: Data?,
        lyricsLines: [LyricLine]?,
        lyricsContent: String? = nil
    ) async -> MediaServerWritebackResult {
        if await isReadOnlySource(id: updated.sourceID) {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        if let linked = await writeViaLinkedStorageIfConfigured(
            original: original,
            updated: updated,
            coverData: coverData,
            lyricsLines: lyricsLines,
            lyricsContent: lyricsContent
        ) {
            return linked
        }
        do {
            let connector = try await connectorForSong(updated)
            guard let writer = connector as? any MediaServerWritebackConnector else {
                return MediaServerWritebackResult(
                    unsupported: ["This media server connector does not support metadata writeback"]
                )
            }
            let sourceType = (try? await sourcesProvider())?.first(where: { $0.id == updated.sourceID })?.type
            let changedFields = TagMetadataWritebackField.changedFields(
                from: original, to: updated, includesCover: coverData?.isEmpty == false
            )
            let writesFnMusicFile = sourceType == .fnMusic
                && !changedFields.intersection(TagMetadataWritebackField.metadataFields.union([.cover])).isEmpty
            defer {
                // A lost response can follow a successful server-side tag edit.
                if writesFnMusicFile { deleteAudioCache(for: original) }
            }
            return await writer.writeScrapedMetadata(
                original: original,
                updated: updated,
                coverData: coverData,
                lyricsLines: lyricsLines,
                lyricsContent: lyricsContent
            )
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }

    func removeLyricsFromMediaServer(for song: Song) async -> MediaServerWritebackResult {
        if await isReadOnlySource(id: song.sourceID) {
            return MediaServerWritebackResult(unsupported: [SourceFileMutationError.readOnly.localizedDescription])
        }
        do {
            let connector = try await connectorForSong(song)
            guard let writer = connector as? any MediaServerWritebackConnector else {
                return MediaServerWritebackResult(
                    unsupported: ["This media server connector does not support lyrics removal"]
                )
            }
            return await writer.removeLyrics(for: song)
        } catch {
            return MediaServerWritebackResult(errors: [error.localizedDescription])
        }
    }
}

/// 删歌本身的文件时，服务器答「没有这个文件」还不够、要接着问清上级文件夹在不在的连接器：盘没挂上、地址少了一段时答的也是这一句。
/// 认成文件没了，资料库里的歌和离线文件会跟着删掉，盘挂回来再扫描也不会加回来。
/// 删除和确认是同一次操作：分成两次调用，中间换了线路，就成了另一台服务器替刚才那台作证。
protocol SongFileDeletingConnector: MusicSourceConnector {
    /// 服务器明说上级文件夹在、是个文件夹，再看一眼文件本身确实不在，才抛「文件不存在」；最后这一眼是因为删的时候盘没挂上、
    /// 看文件夹时可能已经挂回来了。答得含糊、问不出来、中途取消或者重新连过都抛别的错，这首歌先留着。
    /// 删除只发一次，确认不成也不重发；文件夹和文件各最多问一次。只用来删歌；旁边的歌词、封面照旧走 `deleteFile`，不多问。
    func deleteSongFile(at path: String) async throws
}

extension SFTPSource: SongFileDeletingConnector {}

extension WebDAVSource: SongFileDeletingConnector {
    func deleteSongFile(at path: String) async throws {
        let connection = connectionGeneration, root = try serverURL(), file = try fileURL(for: path)
        do { try await deleteFile(at: path) } catch SourceError.fileNotFound {
            try await confirmFolder((path as NSString).deletingLastPathComponent, root: root, connection: connection)
            guard [404, 410].contains(try await look(at: file, connection: connection).status) else {
                throw SourceError.connectionFailed(String(localized: "source_unavailable"))
            }
            try Task.checkCancellation()
            // 中途重新连过，或者地址改成了 /dav：问到的不是刚才删的那个位置。
            guard connectionGeneration == connection, try fileURL(for: path) == file else { throw SourceError.pathNotFound(path) }
            throw SourceError.fileNotFound(path)
        }
    }

    private func confirmFolder(_ path: String, root: URL, connection: UUID) async throws {
        let bare = try fileURL(for: path, relativeTo: root).absoluteString
        guard let url = URL(string: bare.hasSuffix("/") ? bare : bare + "/") else { throw SourceError.pathNotFound(path) }
        let (status, body) = try await look(at: url, connection: connection)
        guard status == 207, WebDAVFolderProof.confirms(body, folder: url) else { throw SourceError.pathNotFound(path) }
    }

    /// 只看这个地址本身（Depth 0），问一次。不走列目录那条路：那边 405 会改问 /dav，地址一律补斜杠，状态行读不懂也照收。
    private func look(at url: URL, connection: UUID) async throws -> (status: Int, body: Data) {
        var request = try makeWebDAVRequest(url: url, method: "PROPFIND")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = WebDAVMultistatusParser.directoryProperties
        guard let quota = WebDAVDirectoryRequestPolicy.quota(url: url, username: username) else { throw URLError(.badURL) }
        do {
            return try await quotaRegistry.execute(for: quota, replay: .never, operation: { [request] in
                let (body, response) = try await self.directoryResponse(for: request, generation: connection)
                // 被转去了别处（http 转成 https 也算）：答的不是问的这个地址，分不清和刚才删的是不是同一台服务器。
                guard let http = response as? HTTPURLResponse, let answered = http.url,
                      WebDAVFolderProof.isSameAddress(answered.absoluteString, as: url),
                      answered.hasDirectoryPath == url.hasDirectoryPath else { throw SourceError.connectionFailed("Invalid WebDAV response") }
                switch http.statusCode {
                case 200...299, 404, 410: return (http.statusCode, body)
                case 401, 403: throw RemoteLocationUnreadableError.accessDenied(url.path)
                default:
                    throw WebDAVDirectoryRequestPolicy.failure(
                        statusCode: http.statusCode, retryAfter: HTTPResponseFailure.retryDelay(from: http), completedWaits: 0
                    )
                }
            })
        } catch let failure as HTTPResponseFailure {
            throw RemoteDirectoryHTTPStatusError(service: "WebDAV", statusCode: failure.statusCode,
                                                retryAfter: failure.retryAfter, isRateLimited: failure.isRateLimited)
        }
    }
}

/// 删歌前看上级文件夹用：207 里要有一条明明白白说「就是问的这个地址，是个文件夹」。列目录的 `WebDAVMultistatusParser` 迁就各家服务器，
/// 写错的、重复的、放错地方的都照收；这里的回答要拿来当「歌没了」的证据，只认 RFC 4918 的写法，有一处对不上就当没说。
final class WebDAVFolderProof: NSObject, XMLParserDelegate {
    private struct Answer {
        var hrefs: [String] = [], resourceTypes = 0, isFolder = false, isMalformed = false
        var isProof: Bool { hrefs.count == 1 && resourceTypes == 1 && isFolder && !isMalformed }
    }
    private struct Propstat { var statuses: [String] = [], resourceTypes = 0, hasCollection = false }

    private static let response = ["multistatus", "response"], href = response + ["href"], overallStatus = response + ["status"]
    private static let propstat = response + ["propstat"], status = propstat + ["status"]
    private static let resourceType = propstat + ["prop", "resourcetype"], collection = resourceType + ["collection"]

    /// 从根到当前标签的名字；不在 `DAV:` 名字空间里的记成空的，和谁都对不上。
    private var path: [String] = [], text = ""
    private var answers: [Answer] = [], propstat = Propstat()

    /// `body` 是拿 `folder` 这个地址问（Depth 0）得到的 207。同一个地址说了两遍、有别的地址掺在同一条里，都不算。
    static func confirms(_ body: Data, folder: URL) -> Bool {
        let proof = WebDAVFolderProof(), parser = XMLParser(data: body)
        parser.shouldProcessNamespaces = true
        parser.delegate = proof
        guard parser.parse(), proof.path.isEmpty else { return false }   // 没收全的，后面还可能有别的话
        let described = proof.answers.filter { $0.hrefs.contains { isSameAddress($0, as: folder) } }
        return described.count == 1 && described[0].isProof
    }

    /// 只写路径的，路径要一样；写了主机的，协议、主机、端口也要一样。列目录认的反代内部地址、换过的前缀，这里都不认。末尾的斜杠不比。
    static func isSameAddress(_ address: String, as url: URL) -> Bool {
        if !address.hasPrefix("/") || address.hasPrefix("//") {
            guard let named = NetworkEndpointIdentity(rawValue: address), named == NetworkEndpointIdentity(url: url) else { return false }
        }
        let paths = WebDAVPathPolicy(basePath: nil)
        guard address.range(of: "%2f", options: .caseInsensitive) == nil,
              let wanted = paths.sourcePath(forHref: url.absoluteString, baseURL: url) else { return false }
        return paths.sourcePath(forHref: address, baseURL: url) == wanted
    }

    /// 「HTTP/1.1 200 OK」这样的一行里的三位数。
    private static func statusCode(_ line: String) -> Int? {
        guard line.range(of: #"^HTTP/[0-9](\.[0-9])? [1-5][0-9]{2}( .*)?$"#, options: .regularExpression) != nil else { return nil }
        return Int(line.split(separator: " ")[1])
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append(namespaceURI == "DAV:" ? elementName : "")
        switch path {
        case Self.response: answers.append(Answer())
        case Self.propstat: propstat = Propstat()
        case Self.href, Self.status: text = ""
        case Self.resourceType: propstat.resourceTypes += 1
        case Self.collection: propstat.hasCollection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if path == Self.href || path == Self.status { text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch path {
        case Self.href: answers[answers.count - 1].hrefs.append(value)
        case Self.overallStatus: answers[answers.count - 1].isMalformed = true   // 有了分项的状态，就不该再有整条的
        case Self.status: propstat.statuses.append(value)
        case Self.propstat:
            // 一组属性一个状态。读不出的属性单独一组、写明 404 或 403 是正常的，不影响别的组。
            let code = propstat.statuses.count == 1 ? Self.statusCode(propstat.statuses[0]) : nil
            if code == nil { answers[answers.count - 1].isMalformed = true }
            answers[answers.count - 1].resourceTypes += propstat.resourceTypes
            if code == 200, propstat.hasCollection { answers[answers.count - 1].isFolder = true }
        default: break
        }
        path.removeLast()
    }
}

extension RoutedMusicSourceConnector: SongFileDeletingConnector {
    func deleteSongFile(at path: String) async throws {
        try await routing.withMutation { try await SourceManager.deleteSongFile(at: path, on: $0) }
    }
}

extension SourceManager {
    /// 删歌本身的文件：分不清「文件没了」和「文件夹没了」的连接器自己再看一眼，别的照旧。
    nonisolated static func deleteSongFile(at path: String, on connector: any MusicSourceConnector) async throws {
        guard let connector = connector as? any SongFileDeletingConnector else { return try await connector.deleteFile(at: path) }
        try await connector.deleteSongFile(at: path)
    }
}

/// 旁边的歌词、封面什么时候能跟着音频删：只有这一次真的删掉了音频。服务器说「本来就没有」时音频可能还在
/// （看不见、盘没挂上），旁边的文件留着，删了就找不回来。
extension SourceManager {
    nonisolated static func sidecarDeletionSongIDs(
        deleting songs: [Song],
        retaining retainedSongs: [Song]
    ) -> Set<String> {
        var retained = Set<String>()
        for song in retainedSongs {
            retained.formUnion(sidecarSharingKeys(for: song))
        }
        var result = Set<String>()
        for song in songs {
            let keys = sidecarSharingKeys(for: song)
            if !keys.isEmpty, retained.isDisjoint(with: keys) { result.insert(song.id) }
        }
        return result
    }

    /// 要删的歌分成两拨：音频确实由这一次删掉的，和别的（本来就没有、没删成、没轮到）。同一个文件的几行算一个。
    nonisolated static func splitByConfirmedDeletion(
        _ songs: [Song], outcomes: [SongFileDeletionOutcome]
    ) -> (deleted: [Song], others: [Song]) {
        typealias FileKey = SourceFileDeletionPolicy.FileKey
        let files = Set(outcomes.lazy.filter { $0.result.audioStatus == .deleted }.map { FileKey($0.song) })
        return (songs.filter { files.contains(FileKey($0)) }, songs.filter { !files.contains(FileKey($0)) })
    }

    /// 删掉音频就能顺手清掉旁边文件的歌。和同一批里另一个文件认同一份歌词、封面的（`a.flac` 和 `a.mp3`）不算：
    /// 那一个不一定删得掉，等整批都有结果再说（见 `finishingSharedSidecars`）。
    nonisolated static func songIDsWithOwnSidecars(_ allowed: Set<String>, in songs: [Song]) async -> Set<String> {
        guard !allowed.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            typealias FileKey = SourceFileDeletionPolicy.FileKey
            var owners: [String: FileKey] = [:]
            var sharing: Set<FileKey> = []
            for song in songs {
                let file = FileKey(song)
                for key in sidecarSharingKeys(for: song) {
                    guard let owner = owners[key] else { owners[key] = file; continue }
                    if owner != file { sharing.formUnion([owner, file]) }
                }
            }
            return Set(songs.lazy.filter { allowed.contains($0.id) && !sharing.contains(FileKey($0)) }.map(\.id))
        }.value
    }

    /// 几个文件共用的歌词、封面：认它的音频全都由这一次删掉了才清。
    func finishingSharedSidecars(
        _ outcomes: [SongFileDeletionOutcome], of songs: [Song], allowed: Set<String>
    ) async -> [SongFileDeletionOutcome] {
        let own = await Self.songIDsWithOwnSidecars(allowed, in: songs)
        guard own.count < allowed.count else { return outcomes }
        let (deleted, others) = Self.splitByConfirmedDeletion(songs, outcomes: outcomes)
        await deleteSidecars(for: deleted.filter { allowed.contains($0.id) && !own.contains($0.id) }, retaining: others)
        return outcomes
    }
}
