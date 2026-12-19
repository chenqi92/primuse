import Foundation
import Observation

/// 一份由输入算出来的值,只在输入变了时重算。
///
/// 输入分两种:调用方给的 `key`(参数、设置里存的值这类不可观察的东西),以及计算时读到的可观察属性
/// (`@Observable` 对象上的)。`key` 相等、读过的可观察属性也都没变时,直接给上次算好的值。
///
/// 读过的可观察属性一变,`invalidations` 当场加一、算好的值作废。在 SwiftUI 的 `body` 里用时视图读着
/// `invalidations`,所以输入一变照样重画并重算;`body` 因为别的原因重跑(上层重画、无关的属性变了)时
/// 不再重算。计算时读到的可观察属性在那一次 `body` 里也照常登记(嵌套的观察会并进外层)。
///
/// 作废回调(`withObservationTracking` 的 `onChange`)是 `@Sendable` 的、可能在别的线程上来,
/// 它连带用到 `Key` 的元类型,所以 `Key` 要能跨隔离域(`SendableMetatype`);具体类型都隐式满足。
@MainActor
@Observable
public final class ObservedDerivation<Key: Equatable & SendableMetatype, Value> {
    /// 读过的可观察输入变了几次。`value(for:compute:)` 读它,用到这个值的地方跟着它更新。
    public private(set) var invalidations = 0
    @ObservationIgnored private var cached: Cached?
    /// 一共算了几次(也给每次计算编号)。
    @ObservationIgnored public private(set) var computeCount = 0

    public init() {}
}

extension ObservedDerivation {
    struct Cached {
        let key: Key
        /// 第几次计算算出来的;那次计算登记的观察只作废它自己。
        let computation: Int
        let value: Value
    }

    /// `key` 和上次一样、上次读过的可观察属性也都没变时给上次的值,否则调 `compute` 重算。
    public func value(for key: Key, compute: () -> Value) -> Value {
        // 先读 `invalidations`:命中缓存时外层(视图的 `body`)只靠它知道输入变了。
        _ = invalidations
        if let cached, cached.key == key {
            return cached.value
        }
        computeCount += 1
        let computation = computeCount
        let value = withObservationTracking(compute) { [weak self] in
            Self.inputChanged(self, computation: computation)
        }
        cached = Cached(key: key, computation: computation, value: value)
        return value
    }

    /// 可观察属性的 `willSet` 里调用。曲库、播放这些对象都在主线程上改,当场作废,紧接着的那次 `body` 就重算;
    /// 不在主线程上的改动排到主线程。
    private nonisolated static func inputChanged(_ derivation: ObservedDerivation?, computation: Int) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { derivation?.invalidate(computation: computation) }
        } else {
            Task { @MainActor in derivation?.invalidate(computation: computation) }
        }
    }

    private func invalidate(computation: Int) {
        // 更早那次计算登记的观察晚到了:手上这一份是之后(换了 key)算的,不归它作废。
        guard cached?.computation == computation else { return }
        cached = nil
        invalidations &+= 1
    }
}
