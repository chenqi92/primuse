import Foundation
#if os(macOS)
import AppKit
#endif

/// Mac 歌曲列表里单击一首歌做什么(设置 › 外观 › 资料库显示 ›「单击歌曲」)。只存在这台 Mac 上。
enum SongRowClickBehavior: String, CaseIterable, Identifiable, Sendable {
    /// 单击选中、双击播放,⌘ 点、⇧ 点多选(同「音乐」App 与 Spotify)。默认。
    case select
    /// 单击就播放(1.15 及以前的做法)。
    case play

    static let storageKey = "primuse.mac.songRowClick"
    static let defaultValue: Self = .select

    var id: String { rawValue }

    var clickSelects: Bool { self == .select }

    var titleKey: String {
        switch self {
        case .select: "song_row_click_select"
        case .play: "song_row_click_play"
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? defaultValue
    }

    static func current(in defaults: UserDefaults = .standard) -> Self {
        resolved(defaults.string(forKey: storageKey))
    }
}

/// 这一下是不是鼠标点的,点了几下、按着哪些修饰键。行的点按回调和按钮动作里读当前事件:
/// 键盘、旁白按下或很早以前的事件都不算点,照行的默认动作(播放)处理。
struct SongRowPointerClick: Equatable, Sendable {
    let clickCount: Int
    let command: Bool
    let shift: Bool

    /// 超过这么久的事件不当成这一下点的(旁白按下时当前事件可能还是早先的一次点按)。
    static let freshness: TimeInterval = 2

    #if os(macOS)
    @MainActor
    static func current(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Self? {
        guard let event = NSApp.currentEvent else { return nil }
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            break
        default:
            return nil
        }
        guard now - event.timestamp < freshness else { return nil }
        return Self(
            clickCount: event.clickCount,
            command: event.modifierFlags.contains(.command),
            shift: event.modifierFlags.contains(.shift)
        )
    }
    #endif
}

@MainActor
extension SongSelectionModel {
    /// 点一行时行自己的那个动作(点按、整行按钮)都走这里。Mac 上按「单击歌曲」设置和修饰键分:
    /// 选中、加选、连选或播放(`SongSelectionDesktopClick`);iPhone、iPad 和键盘、旁白按下照旧播放。
    func performRowPrimaryAction(songID: String, orderedIDs: () -> [String], play: () -> Void) {
        #if os(macOS)
        guard let click = SongRowPointerClick.current() else {
            play()
            return
        }
        let resolved = SongSelectionDesktopClick.resolve(
            isSelecting: isActive,
            command: click.command,
            shift: click.shift,
            clickSelects: SongRowClickBehavior.current().clickSelects,
            clickCount: click.clickCount
        )
        if !apply(resolved, songID: songID, orderedIDs: orderedIDs) {
            play()
        }
        #else
        play()
        #endif
    }
}
