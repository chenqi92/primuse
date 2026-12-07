#if os(tvOS)
import Foundation
import PrimuseKit

extension TVPlaybackCoordinator {
    /// 隧道线路的读取器:端口等第一次读时才有,先放一个按需建的。只对协议直连、能走隧道的源
    /// (SMB、NFS、SFTP)建。
    nonisolated static func palveniConnectReaderCandidate(
        _ candidate: SourceConnectionCandidate,
        source: MusicSource,
        filePath: String,
        credential: SourceCredential?,
        knownLength: Int64?
    ) -> TVRoutedByteRangeReaderCandidate? {
        guard [MusicSourceType.smb, .nfs, .sftp].contains(source.type) else { return nil }
        let reader = TVPalveniConnectByteReader(source: source, candidate: candidate) {
            TVPlaybackCoordinator.makeSingleDirectReader(
                source: $0, filePath: filePath, credential: credential, knownLength: knownLength
            )
        }
        return TVRoutedByteRangeReaderCandidate(kind: candidate.kind, endpoint: nil, reader: reader)
    }
}
#endif
