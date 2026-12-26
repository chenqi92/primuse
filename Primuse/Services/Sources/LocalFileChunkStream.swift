import Foundation

/// 按固定块大小流式读取本地已缓存文件，消费端提前退出或取消时立刻中止后台读任务。
func streamLocalFileChunks(
    at localURL: URL,
    chunkSize: Int = 64 * 1024
) -> AsyncThrowingStream<Data, Error> {
    let effectiveChunkSize = max(1, chunkSize)
    return AsyncThrowingStream { continuation in
        let producer = Task {
            do {
                let handle = try FileHandle(forReadingFrom: localURL)
                defer { try? handle.close() }
                while !Task.isCancelled {
                    try Task.checkCancellation()
                    let chunk = try autoreleasepool { try handle.read(upToCount: effectiveChunkSize) } ?? Data()
                    if chunk.isEmpty { break }
                    continuation.yield(chunk)
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { @Sendable _ in producer.cancel() }
    }
}
