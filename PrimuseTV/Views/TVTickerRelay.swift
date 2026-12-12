#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 接力走字带上的一段：一段评论文字或一张评论卡。
protocol TVTickerItem: Identifiable, Equatable where ID == String {
    /// 和前一段之间空多少点：同一条评论切出来的后续段是 0，紧挨着放。
    var spacingBefore: Double { get }
}

/// 接力走字带（播放页评论横幅、评论页滚动模式）：每段是独立的视图，各自一次线性动画从右沿外
/// 滚到左沿外（`TickerRelay`）；前一段的尾巴离开右沿、再空一个间距时放下一段，滚出去的不带动画拿掉，
/// 一轮放完从头接着放。同一时刻只有两三段活着，不把整批内容拼成一条几万点宽的长带子。
///
/// 每段先在看不见的地方量好宽高（只排版、不画），量好才放。动画交给 SwiftUI 按时间插值这一段的
/// 偏移，不逐帧重算 body；放下一段、拿掉一段才改一次状态。`isRunning` 为 false 时各段原地停住，
/// 恢复后从停住的地方接着走，下一段也按停住时还差的时间再放。不可聚焦，读屏不念。
struct TVTickerRelay<Item: TVTickerItem, Content: View>: View {
    let items: [Item]
    /// 每秒走多少点。
    let speed: Double
    var isRunning = true
    /// 第一段放出前先空走多远（评论页下排比上排晚进场，错开半张卡）。
    var leadInDistance: Double = 0
    @ViewBuilder let content: (Item) -> Content

    @State private var viewportWidth: Double = 0
    @State private var sizes: [String: CGSize] = [:]
    @State private var runs: [TVTickerRun] = []
    @State private var clock = TVTickerRelayClock()

    private struct DriverKey: Equatable {
        var isRunning: Bool
        var viewportWidth: Double
        var measuredCount: Int
    }

    private var contentHeight: CGFloat {
        sizes.values.map(\.height).max() ?? 0
    }

    var body: some View {
        Color.clear
            .frame(height: contentHeight)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    ForEach(runs) { run in
                        if items.indices.contains(run.itemIndex) {
                            TVTickerRunView(
                                width: run.width, start: run.start, speed: speed, isRunning: isRunning,
                                onFinished: { finish(run.id) }
                            ) {
                                content(items[run.itemIndex])
                            }
                        }
                    }
                }
            }
            .background(alignment: .leading) {
                // 量每一段有多宽多高：只排版、不画；全部量好就拿掉。
                if sizes.count < items.count {
                    ZStack(alignment: .leading) {
                        ForEach(items) { item in
                            content(item)
                                .fixedSize()
                                .onGeometryChange(for: CGSize.self) { $0.size } action: { sizes[item.id] = $0 }
                        }
                    }
                    .hidden()
                }
            }
            .clipped()
            .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { viewportWidth = $0 }
            .onChange(of: isRunning) { _, running in
                if !running { clock.pause() }
            }
            .task(id: DriverKey(isRunning: isRunning, viewportWidth: viewportWidth, measuredCount: sizes.count)) {
                await drive()
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    /// 按节拍一段一段地放。量好之前、停住时不放；重新开始时接着上次的节拍，不从头来。
    private func drive() async {
        guard isRunning, viewportWidth > 0, !items.isEmpty else { return }
        let relay = TickerRelay(viewportWidth: viewportWidth, speed: speed)
        clock.resume(leadIn: .seconds(relay.duration(forDistance: leadInDistance)))
        while !Task.isCancelled {
            if let due = clock.nextLaunchAt, due > .now {
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            }
            let index = clock.nextIndex % items.count
            guard let size = sizes[items[index].id] else {
                // 还没量好：量好以后 `measuredCount` 变了，这个任务会重新开始，到时候不算晚放。
                clock.nextLaunchAt = nil
                return
            }
            let due = clock.nextLaunchAt ?? .now
            let lateness = (ContinuousClock.now - due).tvSeconds
            clock.serial += 1
            runs.append(TVTickerRun(
                id: clock.serial, itemIndex: index, width: size.width,
                start: relay.launchPosition(lateness: lateness)
            ))
            let next = items[(index + 1) % items.count]
            let interval = relay.launchInterval(itemWidth: size.width, spacing: next.spacingBefore)
            clock.nextIndex = index + 1
            // 从这一段本该放出的时刻起算，晚放的那一点不往后累积。
            clock.nextLaunchAt = due + .seconds(interval)
        }
    }

    private func finish(_ id: Int) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { runs.removeAll { $0.id == id } }
    }
}

/// 一段已经放出去的走字：第几段、多宽、从哪起步。
private struct TVTickerRun: Identifiable {
    let id: Int
    let itemIndex: Int
    let width: CGFloat
    let start: Double
}

/// 接力的节拍：下一段放哪一个、该什么时候放、停住时还差多久。每段放出都要记，不参与观察。
final class TVTickerRelayClock {
    var nextIndex = 0
    var serial = 0
    var nextLaunchAt: ContinuousClock.Instant?
    private var pausedRemaining: Duration?
    private var hasStarted = false

    /// 开始或恢复：第一次先空走一段；停过的按停住时还差的时间接着等。
    func resume(leadIn: Duration) {
        if let remaining = pausedRemaining {
            pausedRemaining = nil
            nextLaunchAt = .now + remaining
        } else if !hasStarted {
            nextLaunchAt = .now + leadIn
        }
        hasStarted = true
    }

    func pause() {
        guard let due = nextLaunchAt else { return }
        pausedRemaining = max(.zero, due - .now)
        nextLaunchAt = nil
    }
}

/// 走字带上的一段：出现时一次线性动画从起点走到刚好全出左沿；停住时按时间算出此刻的位置，
/// 不带动画落定；恢复时从那里接着走。走完告诉外面拿掉自己。
private struct TVTickerRunView<Content: View>: View {
    let width: CGFloat
    let start: Double
    let speed: Double
    let isRunning: Bool
    let onFinished: () -> Void
    @ViewBuilder let content: Content

    @State private var offset: Double?
    @State private var leg: Leg?

    private struct Leg {
        let from: Double
        let at: ContinuousClock.Instant
    }

    private var relay: TickerRelay { TickerRelay(viewportWidth: 0, speed: speed) }

    var body: some View {
        content
            .fixedSize(horizontal: true, vertical: false)
            .offset(x: offset ?? start)
            .onAppear {
                if isRunning { move(from: start) }
            }
            .onChange(of: isRunning) { _, running in
                if running { move(from: currentPosition) } else { hold() }
            }
            .task(id: isRunning) {
                guard isRunning else { return }
                let remaining = relay.remainingDuration(itemWidth: Double(width), from: currentPosition)
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                onFinished()
            }
    }

    private var currentPosition: Double {
        guard let leg else { return offset ?? start }
        return relay.position(itemWidth: Double(width), from: leg.from, elapsed: (ContinuousClock.now - leg.at).tvSeconds)
    }

    private func move(from position: Double) {
        leg = Leg(from: position, at: .now)
        var settle = Transaction()
        settle.disablesAnimations = true
        withTransaction(settle) { offset = position }
        withAnimation(.linear(duration: relay.remainingDuration(itemWidth: Double(width), from: position))) {
            offset = -Double(width)
        }
    }

    private func hold() {
        let position = currentPosition
        leg = nil
        var settle = Transaction()
        settle.disablesAnimations = true
        withTransaction(settle) { offset = position }
    }
}

private extension Duration {
    /// 换成秒（走字按秒算位置）。
    var tvSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
#endif
