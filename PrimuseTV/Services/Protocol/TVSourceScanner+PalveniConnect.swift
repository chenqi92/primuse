#if os(tvOS)
import Foundation
import PrimuseKit

extension TVSourceScanner {
    /// 隧道线路的目录列举器。端口要到第一次列目录时才拿;先拿占位端口试建一个,建不出来(这种源不列目录)
    /// 就不放这条线路。
    func palveniConnectLister(
        _ candidate: SourceConnectionCandidate, source: MusicSource, credential: SourceCredential?
    ) -> TVDirectoryLister? {
        guard let probe = source.resolvingPalveniConnect(port: 1),
              makeSingleLister(source: probe, credential: credential) != nil else { return nil }
        return TVPalveniConnectDirectoryLister(source: source, candidate: candidate) { [weak self] in
            await self?.makeSingleLister(source: $0, credential: credential)
        }
    }
}
#endif
