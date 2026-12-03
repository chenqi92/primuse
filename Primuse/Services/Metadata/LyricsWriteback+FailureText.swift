import Foundation

extension LyricsWriteback {
    /// 把歌词写入、替换、删除时抛出的错误说成用户看得懂的话。
    ///
    /// 这几条路径都给远端操作套了时限：到点还没完成，等待被取消，抛出来的是取消错误，
    /// 而外层的保存任务并没有被取消。照原样显示就是一句「操作无法完成」，看不出是等得太久。
    /// 这种情况说成连接超时；保存任务真被取消（用户点了取消）时不归这里管，照旧。
    static func failureDescription(_ error: any Error, isSaveCancelled: Bool = Task.isCancelled) -> String {
        if error is CancellationError, !isSaveCancelled {
            return String(localized: "error_connection_timeout")
        }
        return SourceErrorPresentation.userFacingDescription(error)
    }
}
