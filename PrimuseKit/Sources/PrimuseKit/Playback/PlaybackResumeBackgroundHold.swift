import Foundation

/// 中断结束后还要等一会儿才能续播时，先别让系统把 App 挂起(REQ-596)。
///
/// 挂断电话后，系统的「可以续播」常常先到，通话要再过一两秒才真正结束，蓝牙也要等对方放开通话档。
/// 这段时间没有声音在放，App 在后台很快就被挂起，等着的回调和定时检查都停下，要到用户打开 App 才续播。
/// 这里在等的时候占一小段后台时间，等到了、不用等了、或者到了上限就立刻还回去。
@MainActor
public final class PlaybackResumeBackgroundHold<Token: Sendable> {
    private let limit: Duration
    private let interval: Duration
    private let begin: @MainActor (_ expired: @escaping @MainActor () -> Void) -> Token?
    private let end: @MainActor (Token) -> Void
    private var token: Token?
    private var expiredWhileBeginning = false
    private var task: Task<Void, Never>?

    /// - Parameter begin: 向系统要后台时间；要不到时给 nil。系统提前收回时调用 `expired`。
    public init(
        limit: Duration = .seconds(25),
        interval: Duration = .milliseconds(500),
        begin: @escaping @MainActor (_ expired: @escaping @MainActor () -> Void) -> Token?,
        end: @escaping @MainActor (Token) -> Void
    ) {
        self.limit = limit
        self.interval = interval
        self.begin = begin
        self.end = end
    }

    public var isHolding: Bool { token != nil }

    /// 占住后台时间，直到 `isWaiting` 不再成立。已经占着时沿用那一段，不叠加，也不延长上限。
    public func hold(while isWaiting: @escaping @MainActor () -> Bool) {
        guard token == nil, isWaiting() else { return }
        expiredWhileBeginning = false
        guard let granted = begin({ [weak self] in self?.expire() }) else { return }
        // 后台时间已经用完时，系统会在给出凭据之前就通知到期，这时要立刻还。
        guard !expiredWhileBeginning else { return end(granted) }
        token = granted
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        task = Task { @MainActor [weak self, interval] in
            while !Task.isCancelled, clock.now < deadline, isWaiting() {
                try? await Task.sleep(for: interval)
            }
            guard !Task.isCancelled else { return }
            self?.release()
        }
    }

    private func expire() {
        if token == nil { expiredWhileBeginning = true }
        release()
    }

    public func release() {
        task?.cancel()
        task = nil
        guard let token else { return }
        self.token = nil
        end(token)
    }
}
