import CoreFoundation
import Foundation

/// Compute unit policy and crash-sentinel guard for Core ML lyric alignment models.
///
/// Why GPU (`cpuAndGPU` / `all`) is avoided on iOS and tvOS:
/// 1. `MPSGraph` lazy shader specialization during the first `MLModel.prediction(from:)`
///    can abort (`SIGABRT`) on quantized/FP16 lyric models (observed on tvOS 27.x and
///    iOS 27.3 `omniasr-ctc-300m-v2-int8-v1` in `PM-PYT8H2`).
/// 2. iOS terminates background audio apps with `SIGABRT` whenever a Core ML model
///    configured with GPU units submits a Metal command buffer during or after a
///    scene transition to background, whereas CPU + Neural Engine remains permitted.
///
/// Why the guard spans through the first prediction:
/// Core ML defers backend graph compilation/execution until the first `prediction(from:)`
/// call. Clearing the pending sentinel right after `MLModel(contentsOf:)` misses aborts
/// triggered on that first prediction.
public enum WordLyricsComputeUnitChoice: Equatable, Sendable {
    case cpuOnly
    case cpuAndNeuralEngine
}

public struct WordLyricsCoreMLGuardKeys: Sendable {
    public let pendingKey: String
    public let cpuOnlySystemKey: String

    public init(pendingKey: String, cpuOnlySystemKey: String) {
        self.pendingKey = pendingKey
        self.cpuOnlySystemKey = cpuOnlySystemKey
    }
}

public enum WordLyricsCoreMLGuardPolicy {
    /// A CPU retry that never returned leaves no safer backend. Keep its marker intact
    /// across launches until the app, model or OS changes, or the user removes the pack.
    public static func interruptedCPUFallback(
        keys: WordLyricsCoreMLGuardKeys,
        processToken: String,
        scope: String,
        systemVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let pending = defaults.dictionary(forKey: keys.pendingKey) as? [String: String],
              let owner = pending["process"], owner != processToken else { return false }
        return pending["system"] == systemVersion && pending["cpuFallback"] == scope
    }

    /// Settles any unfinished sentinel left by a previous process on the same OS build,
    /// writes a new pending sentinel for `processToken`, and returns the safe compute unit choice.
    ///
    /// Call `completeFirstPrediction(...)` only after the loaded model completes at least one
    /// `prediction(from:)` call, or `clearPending(...)` if loading fails with a catchable Swift error.
    @discardableResult
    public static func beginLoadAndFirstPrediction(
        keys: WordLyricsCoreMLGuardKeys,
        preferred: String? = nil,
        processToken: String,
        cpuFallbackScope: String? = nil,
        requiredConsecutiveAborts: Int = 1,
        systemVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        isTVOS: Bool = defaultIsTVOS,
        defaults: UserDefaults = .standard,
        flushesPreferences: Bool = true
    ) -> (choice: WordLyricsComputeUnitChoice, downgradedFromPreviousAbort: Bool) {
        if isTVOS {
            return (.cpuOnly, false)
        }

        let threshold = max(1, requiredConsecutiveAborts)
        var downgraded = false
        var carryAborts = 0
        if let pending = defaults.dictionary(forKey: keys.pendingKey) as? [String: String],
           pending["system"] == systemVersion,
           pending["process"] != processToken,
           defaults.string(forKey: keys.cpuOnlySystemKey) != systemVersion {
            let observedAborts = max(1, Int(pending["aborts"] ?? "1") ?? 1)
            if observedAborts >= threshold {
                defaults.set(systemVersion, forKey: keys.cpuOnlySystemKey)
                downgraded = true
            } else {
                carryAborts = observedAborts
            }
        }

        let isCPUFallback = defaults.string(forKey: keys.cpuOnlySystemKey) == systemVersion
        let forceCPUOnly = isCPUFallback || preferred == "cpuOnly"
        var pending = ["system": systemVersion, "process": processToken]
        if carryAborts > 0, !isCPUFallback {
            pending["aborts"] = String(carryAborts + 1)
        }
        if isCPUFallback { pending["cpuFallback"] = cpuFallbackScope }
        defaults.set(pending, forKey: keys.pendingKey)
        if flushesPreferences, defaults === UserDefaults.standard {
            CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        }

        return (forceCPUOnly ? .cpuOnly : .cpuAndNeuralEngine, downgraded)
    }

    /// Marks the model's load + first prediction as proven safe for this process.
    public static func completeFirstPrediction(
        keys: WordLyricsCoreMLGuardKeys,
        processToken: String,
        defaults: UserDefaults = .standard
    ) {
        clearPending(keys: keys, processToken: processToken, defaults: defaults)
    }

    /// Clears the pending sentinel when a catchable error occurred (process did not abort),
    /// optionally recording a sticky CPU-only fallback for the current OS version.
    public static func clearPending(
        keys: WordLyricsCoreMLGuardKeys,
        processToken: String,
        stickToCPUOnlyForSystem systemVersion: String? = nil,
        defaults: UserDefaults = .standard
    ) {
        if let systemVersion {
            defaults.set(systemVersion, forKey: keys.cpuOnlySystemKey)
        }
        guard (defaults.dictionary(forKey: keys.pendingKey) as? [String: String])?["process"] == processToken else {
            return
        }
        defaults.removeObject(forKey: keys.pendingKey)
    }

    /// IEEE-754 binary16 -> binary32 conversion shared by lyric alignment `MLMultiArray` decoders.
    @inlinable
    public static func decodeFloat16(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int((bits >> 10) & 0x1F)
        let mant = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            var m = mant
            var e = -14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | fExp | (m << 13))
        } else if exp == 31 {
            return Float(bitPattern: sign | 0x7F80_0000 | (mant << 13))
        } else {
            let fExp = UInt32(exp - 15 + 127) << 23
            return Float(bitPattern: sign | fExp | (mant << 13))
        }
    }

    public static var defaultIsTVOS: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }
}

public enum WordLyricsAlignmentDiskCache {
    public static let maxCachedFiles = 400

    public static var directory: URL {
        let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("WordLyricsAlignments", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    public static func fileURL(songKey: String, lyricsFingerprint: String, versionKey: String, in root: URL = directory) -> URL {
        let raw = "\(songKey)|\(lyricsFingerprint)|\(versionKey)"
        return root.appendingPathComponent("\(fnv1aHex(raw)).json")
    }

    public static func load(songKey: String, lyricsFingerprint: String, versionKey: String, in root: URL = directory) -> WordLyricsTimingOverlay? {
        let url = fileURL(songKey: songKey, lyricsFingerprint: lyricsFingerprint, versionKey: versionKey, in: root)
        guard let data = try? Data(contentsOf: url),
              let overlay = try? JSONDecoder().decode(WordLyricsTimingOverlay.self, from: data),
              overlay.lyricsFingerprint == lyricsFingerprint,
              overlay.engineVersion == WordLyricsTimingOverlay.currentEngineVersion,
              !overlay.isPartial else {
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return overlay
    }

    public static func save(_ overlay: WordLyricsTimingOverlay, songKey: String, versionKey: String, in root: URL = directory) {
        guard !overlay.isPartial else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = fileURL(songKey: songKey, lyricsFingerprint: overlay.lyricsFingerprint, versionKey: versionKey, in: root)
        guard let data = try? JSONEncoder().encode(overlay) else { return }
        try? data.write(to: url, options: .atomic)
        trimIfNeeded(in: root)
    }

    public static func clearAll(in root: URL = directory) {
        try? FileManager.default.removeItem(at: root)
    }

    private static func trimIfNeeded(in root: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ), files.count > maxCachedFiles else { return }
        let sorted = files.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        for url in sorted.prefix(files.count - maxCachedFiles) {
            try? fm.removeItem(at: url)
        }
    }

    private static func fnv1aHex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x00000100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
