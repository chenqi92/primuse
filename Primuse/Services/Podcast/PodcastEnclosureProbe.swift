import Foundation
import PrimuseKit

/// 起播前探播客音频文件:认不认分段、文件多大、统计跳转之后落到哪个 CDN 地址。
///
/// 跳转一跳一跳自己跟:每一跳单独计时(见 `PodcastEnclosureProbePolicy`),链还在往前走就接着等;
/// 某一跳断了只从这一跳重试,不从头再跟一遍。同一集同时只探一次,起播、章节、预取下一集、
/// 起播失败后的重试都等同一个结果。
extension PodcastNetwork {
    /// 一个音频文件在起播那一刻的真实情况。
    struct EnclosureProbe: Sendable {
        /// 跳过统计/重定向之后的地址。之后的分段请求直接打这里,不再每段都经一次下载统计。
        var finalURL: URL
        var totalLength: Int64
        var supportsRange: Bool
        var probedAt: Date
        /// 结果用到什么时候;nil 按默认时长(见 `PodcastEnclosureProbePolicy.expiry`)。
        var expiresAt: Date?

        var usableUntil: Date {
            expiresAt ?? probedAt.addingTimeInterval(PodcastEnclosureProbePolicy.defaultLifetime)
        }
    }

    /// 探测自己的会话:不自动跟跳转(每一跳都要单独计时),单跳超时按策略设。
    private static let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = PodcastEnclosureProbePolicy.hopTimeout
        config.timeoutIntervalForResource = PodcastEnclosureProbePolicy.chainBudget
        config.httpMaximumConnectionsPerHost = 4
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        return TrustedHTTPTransport.makeMediaSession(configuration: config)
    }()

    /// 服务器不认 Range 时会把整个文件发过来:上限压小,超了就当「不支持分段」。
    private static let probeByteLimit = 64 * 1024

    /// 只要两个字节:看服务器认不认 Range、文件到底多大。很多节目的音频地址是动态插播广告的,
    /// feed 里写的长度和真实文件对不上,按它做分段请求会在半路读越界。
    /// `uptime` 是单调时钟(秒),测试可以换掉。
    static func probeEnclosure(
        _ url: URL,
        session suppliedSession: URLSession? = nil,
        quotaRegistry: RequestQuotaRegistry = .shared,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) async -> EnclosureProbe? {
        let session = suppliedSession ?? probeSession
        guard let target = try? await reachableURL(for: url, session: suppliedSession, quotaRegistry: quotaRegistry) else { return nil }
        var request = URLRequest(url: target)
        request.setValue(HTTPRangeProbePolicy.requestHeaderValue, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        var budget = PodcastEnclosureProbePolicy.Budget(startedAt: uptime())
        func elapsed() -> String { "\(Int((uptime() - budget.startedAt) * 1000))ms hops=\(budget.redirects)" }

        while true {
            guard let hopTimeout = budget.hopTimeout(now: uptime()) else {
                plog("🎙️ Enclosure probe gave up after \(elapsed()) host=\(request.url?.host ?? "?")")
                return nil
            }
            request.timeoutInterval = hopTimeout
            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await probeHop(request, session: session, quotaRegistry: quotaRegistry, timeout: hopTimeout)
            } catch let failure as HTTPResponseFailure {
                plog("🎙️ Enclosure probe HTTP \(failure.statusCode) after \(elapsed()) host=\(request.url?.host ?? "?")")
                return nil
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                // 回了整个文件:这一跳就是终点,只是不认分段。
                guard let finalURL = request.url else { return nil }
                plog("🎙️ Enclosure probe: no Range support after \(elapsed()) host=\(finalURL.host ?? "?")")
                return made(finalURL, totalLength: 0, supportsRange: false)
            } catch {
                guard !OperationCancellationPolicy.isCancellation(error), !Task.isCancelled else { return nil }
                if budget.allowsRetry(isTransient: HTTPMediaRedirectRetryPolicy.isRetryable(error: error), now: uptime()) {
                    // 只重试断掉的这一跳,前面跟过的跳转不再走一遍。
                    do { try await Task.sleep(for: .seconds(PodcastEnclosureProbePolicy.retryDelay)) } catch { return nil }
                    continue
                }
                plog("🎙️ Enclosure probe failed after \(elapsed()) host=\(request.url?.host ?? "?"): \(error.localizedDescription)")
                return nil
            }
            let outcome = PodcastEnclosureProbePolicy.classify(
                statusCode: http.statusCode,
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                bodyLength: Int64(data.count),
                hasLocation: http.value(forHTTPHeaderField: "Location") != nil
            )
            let finalURL = http.url ?? request.url ?? target
            switch outcome {
            case .redirect:
                guard budget.noteRedirect(),
                      let next = HTTPMediaRedirectRequestPolicy.redirectedRequest(from: request, response: http) else {
                    plog("🎙️ Enclosure probe stopped at redirect \(http.statusCode) after \(elapsed()) host=\(finalURL.host ?? "?")")
                    return nil
                }
                request = next
            case .ranged(let total):
                plog("🎙️ Enclosure probe done in \(elapsed()) range=true size=\(total / 1024)KB host=\(finalURL.host ?? "?")")
                return made(finalURL, totalLength: total, supportsRange: true)
            case .wholeFile:
                plog("🎙️ Enclosure probe done in \(elapsed()) range=false host=\(finalURL.host ?? "?")")
                return made(finalURL, totalLength: 0, supportsRange: false)
            case .failed(let status):
                plog("🎙️ Enclosure probe HTTP \(status) after \(elapsed()) host=\(finalURL.host ?? "?")")
                return nil
            }
        }
    }

    private static func made(_ finalURL: URL, totalLength: Int64, supportsRange: Bool) -> EnclosureProbe {
        let now = Date()
        return EnclosureProbe(
            finalURL: finalURL,
            totalLength: totalLength,
            supportsRange: supportsRange,
            probedAt: now,
            expiresAt: PodcastEnclosureProbePolicy.expiry(of: finalURL, probedAt: now)
        )
    }

    /// 一跳:不跟跳转,3xx 原样交回。限流与服务器给的冷却按这一跳的主机算,和 feed、章节共用。
    private static func probeHop(
        _ request: URLRequest, session: URLSession, quotaRegistry: RequestQuotaRegistry, timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let quota = RequestQuota(service: .podcast, url: url) else { throw URLError(.badURL) }
        return try await quotaRegistry.execute(for: quota, replay: .never, timeout: timeout, operation: {
            let (data, response) = try await TrustedHTTPTransport.dataWithoutRedirects(
                for: request, session: session, maxBytes: Self.probeByteLimit
            )
            guard let http = response as? HTTPURLResponse else { throw Failure.emptyResponse }
            guard (200...399).contains(http.statusCode) else {
                throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                    retryAfter: HTTPResponseFailure.retryDelay(from: http))
            }
            return (data, http)
        })
    }
}

/// 起播前探过的音频文件,按单集记住(默认半小时,签名地址按它的有效期):重播、拖动、断流恢复都不用再探。
/// 同一集同一音频地址只探一次；订阅源更换地址后，旧任务只给原来的等待者返回结果。
@MainActor
final class PodcastEnclosureProbeCache {
    static let shared = PodcastEnclosureProbeCache()

    private struct Cached {
        let enclosure: URL?
        let probe: PodcastNetwork.EnclosureProbe
    }

    private struct Flight {
        let token: UUID
        let enclosure: URL
        let task: Task<PodcastNetwork.EnclosureProbe?, Never>
    }

    private var probes: [String: Cached] = [:]
    private var inFlight: [String: Flight] = [:]

    /// 还在有效期里的结果。起播、预取据此决定要不要再探。
    func probe(forEpisodeID id: String, now: Date = Date()) -> PodcastNetwork.EnclosureProbe? {
        guard let probe = probes[id]?.probe, now < probe.usableUntil else { return nil }
        return probe
    }

    /// 记着的最后一次结果,过了有效期也给:正在放的这一集拖动、断流恢复要接着用起播时的地址,
    /// 退回 feed 里的统计地址反而要把整条跳转链再跟一遍。
    func lastProbe(forEpisodeID id: String) -> PodcastNetwork.EnclosureProbe? {
        probes[id]?.probe
    }

    func isProbing(episodeID id: String) -> Bool {
        inFlight[id] != nil
    }

    func store(_ probe: PodcastNetwork.EnclosureProbe, forEpisodeID id: String) {
        let source = inFlight[id]?.enclosure ?? probes[id]?.enclosure
        inFlight[id] = nil
        remember(probe, id: id, enclosure: source)
    }

    private func remember(_ probe: PodcastNetwork.EnclosureProbe, id: String, enclosure: URL?) {
        probes[id] = Cached(enclosure: enclosure, probe: probe)
        if probes.count > 200 {
            let now = Date()
            probes = probes.filter { $0.value.probe.usableUntil > now }
        }
    }

    func invalidate(episodeID id: String) {
        probes.removeValue(forKey: id)
        inFlight.removeValue(forKey: id)
    }

    /// 有效的结果直接给;正在探就等那一次;都没有才发起。探到的自己记下,探不到的不记(下次再试)。
    func resolve(
        episodeID id: String,
        enclosure: URL,
        prober: @escaping @Sendable (URL) async -> PodcastNetwork.EnclosureProbe? = { await PodcastNetwork.probeEnclosure($0) }
    ) -> Task<PodcastNetwork.EnclosureProbe?, Never> {
        if let running = inFlight[id], running.enclosure == enclosure { return running.task }
        if let previous = probes[id]?.enclosure, previous != enclosure {
            probes[id] = nil
        }
        if let known = probe(forEpisodeID: id) {
            if probes[id]?.enclosure == nil { remember(known, id: id, enclosure: enclosure) }
            return Task { () -> PodcastNetwork.EnclosureProbe? in known }
        }
        let token = UUID()
        let task = Task { @MainActor [weak self] () -> PodcastNetwork.EnclosureProbe? in
            let result = await prober(enclosure)
            guard let self, self.inFlight[id]?.token == token else { return result }
            self.inFlight[id] = nil
            if let result { self.remember(result, id: id, enclosure: enclosure) }
            return result
        }
        inFlight[id] = Flight(token: token, enclosure: enclosure, task: task)
        return task
    }
}
