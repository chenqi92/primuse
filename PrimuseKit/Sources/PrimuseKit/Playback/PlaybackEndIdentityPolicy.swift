import Foundation

/// An AVPlayer end notification is valid only for the item that is both still
/// active in the engine and still installed on the player. This rejects queued
/// notifications from an item detached by a newer selection or cancellation.
public enum PlaybackEndIdentityPolicy {
    public static func shouldAdvance<ItemID: Equatable>(
        endedItemID: ItemID,
        activeItemID: ItemID?,
        currentItemID: ItemID?
    ) -> Bool {
        endedItemID == activeItemID && endedItemID == currentItemID
    }

    /// 同一个文件里的下一首分轨接着用同一个 item 时，上一首到点留下的结束通知会晚一步送到；item 一样，
    /// 上面的核对认不出它已经过时，只能看播放头：离这一首的终点（分轨终点，没有就是文件结尾）还远，
    /// 就不是这一首放完了。播放头或终点读不出时照旧当作放完，不卡在原地。
    public static func reusedItemReachedEnd(
        playhead: Double,
        segmentEnd: Double?,
        itemDuration: Double,
        tolerance: Double = 1.5
    ) -> Bool {
        let end = segmentEnd ?? itemDuration
        guard playhead.isFinite, end.isFinite, end > 0 else { return true }
        return playhead >= end - tolerance
    }
}
