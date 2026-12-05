import Foundation
import PrimuseKit

// Palveni Connect 线路接进音乐源的连接器:隧道的端口要等第一次连接时才拿到,所以路由器里这条线路的连接器
// 按需建(`RoutedConnectorCandidate.resolve`),连接检查先单独开一次隧道。

extension SourceManager {
    /// 隧道候选在路由器握手前要做的事:向端点池要本机回环端口,按端口投影出连接用的副本,建出它的连接器。
    /// 别的候选返回 nil。
    func palveniConnectConnectorResolver(
        for source: MusicSource,
        candidate: SourceConnectionCandidate
    ) -> (@Sendable () async throws -> any MusicSourceConnector)? {
        guard candidate.kind == .palveniConnect else { return nil }
        let ports = PalveniConnectEndpointPool.shared
        return { [weak self] in
            let resolved = try await source.routedSource(for: candidate, palveniConnectPorts: ports)
            guard let self else { throw CancellationError() }
            return await self.directConnector(for: resolved)
        }
    }

    /// 连接检查里一条线路要不要先多走一步「解析中转 / 开隧道」。
    static func diagnosticRelayStages(_ kind: SourceConnectionCandidateKind?) -> Int {
        kind == .vendorRemote || kind == .palveniConnect ? 1 : 0
    }

    /// 连接检查里的隧道一步:先开隧道拿本机端口,登录与列目录都走这个端口。别的线路原样返回。
    /// 前面的检查没过时这一步记为跳过。
    func palveniConnectDiagnosticCandidate(
        for candidate: SourceConnectionCandidate?,
        source: MusicSource,
        available: inout Bool,
        title: (String) -> String,
        perform: (String, @Sendable () async throws -> SourceDiagnosticCheck) async -> Bool,
        skip: (String) async -> Void
    ) async -> SourceConnectionCandidate? {
        guard candidate?.kind == .palveniConnect else { return candidate }
        let tunnelTitle = title(String(localized: "source_diag_palveni_tunnel_title"))
        guard available else {
            await skip(tunnelTitle)
            return candidate
        }
        let tunnel = PalveniConnectDiagnosticTunnel()
        available = await perform(tunnelTitle) { await tunnel.check(source: source, title: tunnelTitle) }
        return await tunnel.candidate ?? candidate
    }

    /// 判断「源连不上」时算哪些线路。隧道只在登录着、节点没有报不在线时算一条可能通的线路 ——
    /// 它没有能探测的地址,算进去这个源就永远是「也许连得上」。
    func availabilityCandidates(for source: MusicSource) -> [SourceConnectionCandidate] {
        source.connectionCandidates.filter { candidate in
            candidate.kind != .palveniConnect || PalveniConnectService.shared.mayReach(source.palveniConnect)
        }
    }
}

/// 连接检查里的「隧道」一项:开隧道、拿端口,记下解析好的候选给后面的登录和列目录用。
actor PalveniConnectDiagnosticTunnel {
    private(set) var candidate: SourceConnectionCandidate?

    func check(source: MusicSource, title: String) async -> SourceDiagnosticCheck {
        guard let binding = source.usablePalveniConnectBinding else {
            return SourceDiagnosticCheck(
                status: .failed, title: title,
                message: String(localized: "palveni_connect_error_invalid")
            )
        }
        do {
            // 用户自己点的检查:之前记过这个网络下直连不通也真去连一次。
            let port = try await PalveniConnectEndpointPool.shared.loopbackPort(for: binding, retryingDirectPath: true)
            candidate = SourceConnectionCandidate(
                kind: .palveniConnect,
                endpoint: SourceConnectionEndpoint(
                    host: PalveniConnectBinding.loopbackHost, port: Int(port), useSsl: binding.usesTLS
                )
            )
        } catch {
            return SourceDiagnosticCheck(
                status: .failed, title: title,
                message: PalveniConnectEndpointPool.message(for: error),
                suggestion: String(localized: "palveni_connect_diag_tunnel_suggestion")
            )
        }
        let status = await PalveniConnectEndpointPool.shared.pathStatus(for: binding)
        let path = status.map { String(localized: String.LocalizationValue($0.localizationKey)) }
        return SourceDiagnosticCheck(
            status: status == .waitingForDirect ? .warning : .passed,
            title: title,
            message: path.map {
                String(format: String(localized: "palveni_connect_diag_tunnel_ok_format"), binding.displayDescription, $0)
            } ?? String(format: String(localized: "palveni_connect_diag_tunnel_open_format"), binding.displayDescription)
        )
    }
}
