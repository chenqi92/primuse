import Foundation

public extension FileHandle {
    /// 从当前位置一块一块读到文件末尾，每块处理完马上放掉。
    ///
    /// `read(upToCount:)` 交回来的数据挂在自动释放池上：在 Swift 并发的线程上连着读，
    /// 中间没有让出，池子要等整段做完才清，读完一个 600 MB 的文件就占住 600 MB。
    /// 整份核对、复制大文件一律走这里，不直接写 `while let chunk = try read(upToCount:)`。
    func forEachChunk(ofSize size: Int = 1 << 20, _ body: (Data) throws -> Void) throws {
        while try autoreleasepool(invoking: {
            guard let chunk = try read(upToCount: size), !chunk.isEmpty else { return false }
            try body(chunk)
            return true
        }) {}
    }
}
