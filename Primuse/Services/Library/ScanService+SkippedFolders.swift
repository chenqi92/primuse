import Foundation

extension ScanService.ScanState {
    /// 扫完了，但有几个子文件夹读不出来、跳过了（见 `ScanUnreadableDirectoryPolicy`）：源卡片上说一句。
    /// 卡片上已经挂着别的提示（等确认删除、重读标签的结果）时不盖掉它。
    func notingSkippedUnreadableFolders(_ count: Int) -> Self {
        guard count > 0, reconciliationMessage == nil else { return self }
        var state = self
        state.reconciliationMessage = String(format: String(localized: "scan_skipped_unreadable_folders_format"), count)
        return state
    }
}
