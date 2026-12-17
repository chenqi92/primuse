import Foundation
import PrimuseKit
import SMBKit
import XCTest
@testable import PrimuseTV

final class TVSMBKitReaderTests: XCTestCase {
    func testResolveAndNormalizeSharePaths() {
        let withShare = SMBByteReader.resolve(share: "Music", path: "/Music/Albums/Song.flac")
        XCTAssertEqual(withShare.share, "Music")
        XCTAssertEqual(withShare.relative, "/Albums/Song.flac")

        let withoutShare = SMBByteReader.resolve(share: "", path: "/Music/Classical/Opus1.flac")
        XCTAssertEqual(withoutShare.share, "Music")
        XCTAssertEqual(withoutShare.relative, "/Classical/Opus1.flac")

        let rootOnly = SMBByteReader.resolve(share: "", path: "/")
        XCTAssertEqual(rootOnly.share, "")
        XCTAssertEqual(rootOnly.relative, "/")
    }

    func testByteReaderReusesPersistentFileHandleConcurrentCloseSafetyAndListerFiltering() async throws {
        let mock = TVPrimuseInMemorySMB2Transport(files: [
            "Albums/Song.flac": Data("fLaC-0123456789-HI-RES-STREAM".utf8),
            "Albums/.hidden": Data("ignore".utf8),
        ])
        let source = MusicSource(
            id: "tv-smb-1",
            name: "NAS",
            type: .smb,
            host: "127.0.0.1",
            port: 14455,
            username: "guest",
            shareName: "Music"
        )

        let reader = try XCTUnwrap(SMBByteReader(
            source: source,
            filePath: "/Music/Albums/Song.flac",
            credential: nil,
            transportFactory: { mock }
        ))
        let total = try await reader.contentLength()
        XCTAssertEqual(total, 29)

        let first = try await reader.read(offset: 0, length: 4)
        let second = try await reader.read(offset: 16, length: 13)
        XCTAssertEqual(String(decoding: first, as: UTF8.self), "fLaC")
        XCTAssertEqual(String(decoding: second, as: UTF8.self), "HI-RES-STREAM")
        XCTAssertEqual(mock.fileCreateCount, 1, "Persistent SMBFileReader must open remote handle only once across range reads")
        await reader.close()

        // Concurrent batch close stress (verifies zero global active_contexts race under parallel reader teardown)
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    let itemTransport = TVPrimuseInMemorySMB2Transport(files: [
                        "Albums/Song\(idx).flac": Data("fLaC-DATA-\(idx)".utf8),
                    ])
                    guard let r = SMBByteReader(
                        source: source,
                        filePath: "/Music/Albums/Song\(idx).flac",
                        credential: nil,
                        transportFactory: { itemTransport }
                    ) else { return }
                    _ = try? await r.read(offset: 0, length: 4)
                    await r.close()
                }
            }
        }

        let listerMock = TVPrimuseInMemorySMB2Transport(files: [
            "Albums/Song.flac": Data("fLaC-0123456789-HI-RES-STREAM".utf8),
            "Albums/.hidden": Data("ignore".utf8),
        ])
        let lister = try XCTUnwrap(TVSMBLister(source: source, credential: nil, transportFactory: { listerMock }))
        let entries = try await lister.list("/Albums")
        XCTAssertEqual(entries.map(\.name), ["Song.flac"])
        await lister.close()
    }
}

private final class TVPrimuseInMemorySMB2Transport: SMBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data]
    private var handles: [UInt64: (path: String, isDir: Bool, queried: Bool)] = [:]
    private var nextHandle: UInt64 = 1
    private var inbox: [Data] = []
    private var waiters: [CheckedContinuation<Data, Error>] = []
    private var closed = false
    private(set) var fileCreateCount = 0

    init(files: [String: Data]) {
        self.files = files
    }

    func connect() async throws {}

    func close() async {
        let pending: [CheckedContinuation<Data, Error>] = lock.withLock {
            closed = true
            let w = waiters
            waiters.removeAll()
            return w
        }
        for w in pending {
            w.resume(throwing: SMBError.transportClosed)
        }
    }

    func receiveFrame() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                if closed {
                    cont.resume(throwing: SMBError.transportClosed)
                } else if !inbox.isEmpty {
                    cont.resume(returning: inbox.removeFirst())
                } else {
                    waiters.append(cont)
                }
            }
        }
    }

    func sendFrame(_ payload: Data) async throws {
        let reply = try lock.withLock { try processFrame(payload) }
        guard !reply.isEmpty else { return }
        let waiter: CheckedContinuation<Data, Error>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            inbox.append(reply)
            return nil
        }
        waiter?.resume(returning: reply)
    }

    private func processFrame(_ frame: Data) throws -> Data {
        let requests = try SMB2Header.splitCompoundChain(frame)
        var out = Data()
        for (idx, req) in requests.enumerated() {
            let hdr = req.header
            let body = Data(req.rawPDU.dropFirst(64))
            if hdr.command == .cancel { continue }
            let (status, respBody) = handle(command: hdr.command, body: body)
            var pdu = Data()
            pdu.append(SMB2Header(
                creditCharge: hdr.creditCharge,
                status: status,
                command: hdr.command,
                creditRequestResponse: max(16, hdr.creditRequestResponse),
                flags: .serverToRedirector,
                nextCommand: 0,
                messageID: hdr.messageID,
                treeID: hdr.command == .treeConnect ? 1 : hdr.treeID,
                sessionID: hdr.command == .negotiate ? 0 : 0x2001
            ).encoded())
            pdu.append(respBody)
            if idx + 1 < requests.count {
                let pad = (8 - (pdu.count % 8)) % 8
                if pad > 0 { pdu.append(Data(count: pad)) }
                var nextOff = UInt32(pdu.count).littleEndian
                withUnsafeBytes(of: &nextOff) { pdu.replaceSubrange(20..<24, with: $0) }
            }
            out.append(pdu)
        }
        return out
    }

    private func handle(command: SMBCommand, body: Data) -> (NTStatus, Data) {
        switch command {
        case .negotiate:
            var b = Data(count: 64)
            w16(&b, 0, 65); w16(&b, 2, 1); w16(&b, 4, 0x0210)
            w32(&b, 24, 0x04); w32(&b, 28, 1_048_576); w32(&b, 32, 1_048_576); w32(&b, 36, 1_048_576)
            return (.success, b)
        case .sessionSetup:
            var b = Data(count: 8)
            w16(&b, 0, 9); w16(&b, 2, 1); w16(&b, 4, 72)
            return (.success, b)
        case .treeConnect:
            var b = Data(count: 16)
            w16(&b, 0, 16); b[2] = 1; w32(&b, 12, 0x001F_01FF)
            return (.success, b)
        case .treeDisconnect, .logoff, .echo:
            var b = Data(count: 4); w16(&b, 0, 4)
            return (.success, b)
        case .create:
            let opts = r32(body, 40)
            let nameOff = Int(r16(body, 44)) - 64
            let nameLen = Int(r16(body, 46))
            let name = (nameLen > 0 && nameOff >= 0 && nameOff + nameLen <= body.count)
                ? (String(data: body[nameOff..<(nameOff + nameLen)], encoding: .utf16LittleEndian) ?? "")
                    .replacingOccurrences(of: "\\", with: "/")
                : ""
            let isDir = (opts & 1) != 0
            if !isDir {
                guard let data = files[name] else {
                    var err = Data(count: 9); w16(&err, 0, 9)
                    return (.objectNameNotFound, err)
                }
                fileCreateCount += 1
                let h = nextHandle; nextHandle += 1
                handles[h] = (name, false, false)
                var b = Data(count: 88)
                w16(&b, 0, 89); w64(&b, 40, UInt64(data.count)); w64(&b, 48, UInt64(data.count))
                w32(&b, 56, 0x80); w64(&b, 64, h); w64(&b, 72, h)
                return (.success, b)
            } else {
                let h = nextHandle; nextHandle += 1
                handles[h] = (name, true, false)
                var b = Data(count: 88)
                w16(&b, 0, 89); w32(&b, 56, 0x10); w64(&b, 64, h); w64(&b, 72, h)
                return (.success, b)
            }
        case .queryDirectory:
            let h = r64(body, 8)
            guard var entry = handles[h], entry.isDir else {
                var err = Data(count: 9); w16(&err, 0, 9); return (.fileClosed, err)
            }
            if entry.queried {
                var err = Data(count: 9); w16(&err, 0, 9); return (.noMoreFiles, err)
            }
            entry.queried = true
            handles[h] = entry
            let prefix = entry.path.isEmpty ? "" : (entry.path + "/")
            let rows = files.compactMap { (k, v) -> (String, Int)? in
                guard k.hasPrefix(prefix) else { return nil }
                let rem = String(k.dropFirst(prefix.count))
                return (!rem.isEmpty && !rem.contains("/")) ? (rem, v.count) : nil
            }
            var dirBuf = Data()
            for (i, row) in rows.enumerated() {
                let u16 = row.0.data(using: .utf16LittleEndian) ?? Data()
                var rec = Data(count: 104 + u16.count)
                w64(&rec, 40, UInt64(row.1)); w64(&rec, 48, UInt64(row.1))
                w32(&rec, 56, 0x80); w32(&rec, 60, UInt32(u16.count))
                rec.replaceSubrange(104..<(104 + u16.count), with: u16)
                if i + 1 < rows.count {
                    let pad = (8 - (rec.count % 8)) % 8
                    if pad > 0 { rec.append(Data(count: pad)) }
                    w32(&rec, 0, UInt32(rec.count))
                }
                dirBuf.append(rec)
            }
            var resp = Data(count: 8 + dirBuf.count)
            w16(&resp, 0, 9); w16(&resp, 2, 72); w32(&resp, 4, UInt32(dirBuf.count))
            resp.replaceSubrange(8..<(8 + dirBuf.count), with: dirBuf)
            return (.success, resp)
        case .read:
            let len = Int(r32(body, 4))
            let off = Int(r64(body, 8))
            let h = r64(body, 16)
            guard let entry = handles[h], let data = files[entry.path] else {
                var err = Data(count: 9); w16(&err, 0, 9); return (.fileClosed, err)
            }
            let slice = Data(data[off..<min(data.count, off + len)])
            var resp = Data(count: 16 + slice.count)
            w16(&resp, 0, 17); resp[2] = 80; w32(&resp, 4, UInt32(slice.count))
            resp.replaceSubrange(16..<(16 + slice.count), with: slice)
            return (.success, resp)
        case .close:
            handles.removeValue(forKey: r64(body, 8))
            var b = Data(count: 60); w16(&b, 0, 60)
            return (.success, b)
        default:
            var err = Data(count: 9); w16(&err, 0, 9)
            return (.notSupported, err)
        }
    }

    private func r16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[d.startIndex + o]) | (UInt16(d[d.startIndex + o + 1]) << 8)
    }
    private func r32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(r16(d, o)) | (UInt32(r16(d, o + 2)) << 16)
    }
    private func r64(_ d: Data, _ o: Int) -> UInt64 {
        UInt64(r32(d, o)) | (UInt64(r32(d, o + 4)) << 32)
    }
    private func w16(_ d: inout Data, _ o: Int, _ v: UInt16) {
        d[o] = UInt8(v & 0xFF); d[o + 1] = UInt8(v >> 8)
    }
    private func w32(_ d: inout Data, _ o: Int, _ v: UInt32) {
        w16(&d, o, UInt16(v & 0xFFFF)); w16(&d, o + 2, UInt16(v >> 16))
    }
    private func w64(_ d: inout Data, _ o: Int, _ v: UInt64) {
        w32(&d, o, UInt32(v & 0xFFFF_FFFF)); w32(&d, o + 4, UInt32(v >> 32))
    }
}
