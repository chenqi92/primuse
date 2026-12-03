import Foundation

/// 从别的线程抓主线程的调用栈: 挂起它, 读寄存器, 顺着帧指针链把返回地址抄下来,
/// 再恢复。挂起期间不能分配内存、不能打日志(主线程可能正拿着 malloc 的锁),
/// 所以缓冲区先开好, 读栈用 `vm_read_overwrite` 而不是直接解引用, 符号化放在恢复之后。
/// 只在诊断日志模式下用(`RuntimeDiagnosticsSampler`,Debug 构建);常规模式不调用。
/// 只支持 arm64(真机与 Apple 芯片的 Mac); 别的架构返回空。
///
/// 走到异步函数的帧时,线程栈上再往下只剩执行器:它的调用方在异步上下文链上。这时顺着链把每一层调用方 await 之后接着跑的
/// 那段(「await resume partial function for …」)抄下来 —— 不然栈停在执行器那一帧,看不出是谁在主线程上同步读目录。
enum MainThreadStackSampler {
    /// Debug 构建的 SwiftUI 栈很深,48 帧常常还没到 App 自己的调用方就截断了。
    static let maximumFrames = 128
    /// arm64 上 Swift 异步函数的帧:存着的上一帧帧指针第 60 位置 1,这一帧的异步上下文放在帧指针下面 8 字节。
    private static let asyncFrameFlag: UInt64 = 1 << 60
    /// 地址位(去掉标记位与可能有的指针签名)。
    private static let addressMask: UInt64 = 0x0000_7FFF_FFFF_FFFF

    static func capture(thread: thread_t) -> [UInt] {
        #if arch(arm64)
        var frames = [UInt](repeating: 0, count: maximumFrames)
        var count = 0
        guard thread_suspend(thread) == KERN_SUCCESS else { return [] }
        frames.withUnsafeMutableBufferPointer { buffer in
            var state = arm_thread_state64_t()
            var stateCount = mach_msg_type_number_t(
                MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size
            )
            let result = withUnsafeMutablePointer(to: &state) {
                $0.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) {
                    thread_get_state(thread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &stateCount)
                }
            }
            guard result == KERN_SUCCESS else { return }
            buffer[count] = UInt(state.__pc); count += 1
            if state.__lr != 0 { buffer[count] = UInt(state.__lr); count += 1 }
            var framePointer = state.__fp
            while count < buffer.count, framePointer != 0, framePointer % 16 == 0 {
                guard let saved = readPair(at: framePointer), saved.1 != 0 else { break }
                if saved.0 & asyncFrameFlag != 0 {
                    // 这一帧是异步函数,它在线程栈上的「调用方」只是执行器。
                    let before = count
                    appendAsyncCallers(contextSlot: framePointer &- 8, into: buffer, count: &count)
                    if count == before { buffer[count] = UInt(saved.1); count += 1 }
                    break
                }
                buffer[count] = UInt(saved.1); count += 1
                // 栈向低地址生长, 上一帧的帧指针必须更高; 否则链断了。
                guard saved.0 > framePointer else { break }
                framePointer = saved.0
            }
        }
        thread_resume(thread)
        return Array(frames.prefix(count))
        #else
        return []
        #endif
    }

    #if arch(arm64)
    /// 读 16 个字节(两个机器字);读不了为 nil。线程挂起期间调用:不分配内存。
    private static func readPair(at address: UInt64) -> (UInt64, UInt64)? {
        var saved: (UInt64, UInt64) = (0, 0)
        var read: vm_size_t = 0
        let status = withUnsafeMutablePointer(to: &saved) {
            vm_read_overwrite(mach_task_self_, vm_address_t(address), 16, vm_address_t(UInt(bitPattern: $0)), &read)
        }
        return status == KERN_SUCCESS && read == 16 ? saved : nil
    }

    /// 异步上下文的头两个字:上一层的上下文、上一层接着跑的地方。从 `contextSlot` 里存的那一层起往上抄,抄到链尾或缓冲区满。
    private static func appendAsyncCallers(
        contextSlot: UInt64, into buffer: UnsafeMutableBufferPointer<UInt>, count: inout Int
    ) {
        guard let slot = readPair(at: contextSlot) else { return }
        var context = slot.0 & addressMask
        while count < buffer.count, context != 0, context % 8 == 0, let header = readPair(at: context) {
            let resume = header.1 & addressMask
            guard resume != 0 else { return }
            buffer[count] = UInt(resume); count += 1
            context = header.0 & addressMask
        }
    }
    #endif

    private typealias Demangle = @convention(c) (
        UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32
    ) -> UnsafeMutablePointer<CChar>?

    private static let demangle: Demangle? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
        return unsafeBitCast(symbol, to: Demangle.self)
    }()

    /// 「符号+偏移」; 没有符号(Release 包)时写「镜像名+偏移」, 拿 dSYM 用
    /// `atos -l 0x100000000` 加上这个偏移就能还原。
    static func describe(_ address: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else {
            return String(format: "0x%lx", address)
        }
        if let symbol = info.dli_sname, let start = info.dli_saddr {
            var name = String(cString: symbol)
            if name.hasPrefix("$s") || name.hasPrefix("_$s"),
               let demangle, let demangled = demangle(symbol, strlen(symbol), nil, nil, 0) {
                name = String(cString: demangled)
                free(demangled)
            }
            if name.count > 96 { name = String(name.prefix(96)) + "…" }
            return "\(name)+\(address - UInt(bitPattern: start))"
        }
        let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
        let base = info.dli_fbase.map { UInt(bitPattern: $0) } ?? 0
        return String(format: "%@+0x%lx", image, base <= address ? address - base : address)
    }
}
