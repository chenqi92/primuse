import PrimuseKit
import SwiftUI

extension SourceConnectionRouteText {
    /// 线路条上写的地址。隧道没有自己的地址:写节点和服务。
    static func address(for candidate: SourceConnectionCandidate, in source: MusicSource) -> String {
        if candidate.kind == .palveniConnect, let binding = source.palveniConnect {
            return binding.displayDescription
        }
        return address(for: candidate, sourceType: source.type)
    }
}

extension PalveniConnectPathLabel {
    /// 线路条上隧道那一格:当前线路是隧道时写它走的是直连还是中转,别的线路什么也不画。
    @ViewBuilder
    static func route(_ candidate: SourceConnectionCandidate, in source: MusicSource, isActive: Bool) -> some View {
        if candidate.kind == .palveniConnect, isActive, let binding = source.palveniConnect {
            PalveniConnectPathLabel(binding: binding)
        }
    }
}
