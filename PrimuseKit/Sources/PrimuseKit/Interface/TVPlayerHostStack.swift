import Foundation

/// Apple TV 播放页弹出后焦点先落在哪:主按钮(封面、电台的播放键),还是进度条(遥控器长按播放键)。
public enum TVPlayerInitialFocus: Equatable, Sendable {
    case primary
    case scrubber
}

/// 一次「把焦点放到播放页某处」的请求。`serial` 每次加一:同一种焦点连着请求两次,播放页也认得出是新的。
public struct TVPlayerFocusRequest: Equatable, Sendable {
    public let serial: Int
    public let focus: TVPlayerInitialFocus

    public init(serial: Int, focus: TVPlayerInitialFocus) {
        self.serial = serial
        self.focus = focus
    }
}

/// Apple TV 的播放页由哪一层全屏页弹出。
///
/// 根视图和每一层弹出的整页(专辑页、艺人页、章节页,播放页里又弹的页……)出现时入栈、消失时出栈。
/// 开播时锁定此刻的栈顶为弹出者:播放页盖在那一层上面,按 Menu 回到那一层;之后在播放页里再弹的页
/// 入栈也不会把播放页挪走。弹出者被下层关掉(出栈)时播放页跟着复位,不会悬着一个没人弹的播放页。
public struct TVPlayerHostStack: Equatable, Sendable {
    public enum PresentResult: Equatable, Sendable {
        /// 播放页由栈顶那一层弹出。
        case presented
        /// 播放页已经开着:只换焦点请求,不重开。
        case refocused
        /// 还没有能弹出播放页的层(根视图还没出现)。
        case ignored
    }

    /// 能弹出播放页的各层,按出现先后;根视图在最底下。
    public private(set) var hosts: [UUID] = []
    public private(set) var isPresented = false
    /// 锁定的弹出者,只在 `isPresented` 时有值。
    public private(set) var presenter: UUID?
    public private(set) var focusRequest = TVPlayerFocusRequest(serial: 0, focus: .primary)

    public init() {}

    /// 一层出现。已经在栈里(又出现了一次)就挪到栈顶。
    public mutating func push(_ id: UUID) {
        hosts.removeAll { $0 == id }
        hosts.append(id)
    }

    /// 一层消失。返回 true 表示它正是弹出者,播放页随之复位。
    @discardableResult
    public mutating func pop(_ id: UUID) -> Bool {
        hosts.removeAll { $0 == id }
        guard isPresented, presenter == id else { return false }
        isPresented = false
        presenter = nil
        return true
    }

    /// 打开播放页。已经开着时只换焦点请求;栈是空的时什么也不做。
    @discardableResult
    public mutating func present(focus: TVPlayerInitialFocus = .primary) -> PresentResult {
        if isPresented {
            focusRequest = TVPlayerFocusRequest(serial: focusRequest.serial &+ 1, focus: focus)
            return .refocused
        }
        guard let top = hosts.last else { return .ignored }
        presenter = top
        isPresented = true
        focusRequest = TVPlayerFocusRequest(serial: focusRequest.serial &+ 1, focus: focus)
        return .presented
    }

    /// 关掉播放页。焦点请求的序号留着,下一次接着往上加。
    public mutating func dismiss() {
        isPresented = false
        presenter = nil
    }

    /// 这一层此刻该不该把播放页盖上来。
    public func shouldPresent(hostID: UUID) -> Bool {
        isPresented && presenter == hostID
    }
}
