import Foundation
import Testing
@testable import PrimuseKit

@Suite("Reading a file in chunks")
struct FileHandleChunksTests {
    private final class Tally { var alive = 0 }

    /// Stands in for the bytes `read(upToCount:)` leaves in the autorelease pool.
    private final class Autoreleased {
        let tally: Tally
        init(_ tally: Tally) { self.tally = tally; tally.alive += 1 }
        deinit { tally.alive -= 1 }
    }

    private let bytes = Data((0..<(5 << 16) + 77).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 8)) })

    private func withFile(_ body: (FileHandle) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FileHandleChunksTests-\(UUID().uuidString)")
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try body(handle)
    }

    @Test("Everything after the current position arrives in order, and a chunk is let go before the next is read")
    func readsInOrderAndReleases() throws {
        try withFile { handle in
            try handle.seek(toOffset: 1000)
            var read = Data(), sizes: [Int] = []
            let tally = Tally()
            try handle.forEachChunk(ofSize: 1 << 16) { chunk in
                #expect(tally.alive == 0)
                _ = Unmanaged.passRetained(Autoreleased(tally)).autorelease()
                #expect(tally.alive == 1)
                read.append(chunk)
                sizes.append(chunk.count)
            }
            #expect(tally.alive == 0)
            #expect(read == bytes.dropFirst(1000))
            #expect(sizes == [1 << 16, 1 << 16, 1 << 16, 1 << 16, (1 << 16) - 1000 + 77])
        }
    }

    @Test("An error thrown for a chunk stops the reading there")
    func stopsAtTheFirstError() throws {
        try withFile { handle in
            var chunks = 0
            #expect(throws: CocoaError.self) {
                try handle.forEachChunk(ofSize: 1 << 16) { _ in
                    chunks += 1
                    if chunks == 2 { throw CocoaError(.fileWriteOutOfSpace) }
                }
            }
            #expect(chunks == 2)
            let position = try handle.offset()
            #expect(position == 2 << 16)
        }
    }

    @Test("Nothing is handed over at the end of the file")
    func endOfFile() throws {
        try withFile { handle in
            try handle.seekToEnd()
            try handle.forEachChunk { _ in Issue.record("no bytes are left") }
        }
    }
}
