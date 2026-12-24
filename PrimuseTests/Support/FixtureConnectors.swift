import Foundation
import PrimuseKit
@testable import Primuse

/// 目录里不带大小、问了也报不出大小,文件也取不到的源。
final class SizelessConnector: RemoteFileSizeProvidingConnector, @unchecked Sendable {
    let sourceID: String

    init(sourceID: String) { self.sourceID = sourceID }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { AsyncThrowingStream { $0.finish() } }
    func remoteFileSize(forPath path: String) async throws -> Int64? { nil }
}

/// 每首都给同一个本机文件。
actor OneFileConnector: MusicSourceConnector {
    let sourceID: String
    private let file: URL

    init(sourceID: String, file: URL) {
        self.sourceID = sourceID
        self.file = file
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { file }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
