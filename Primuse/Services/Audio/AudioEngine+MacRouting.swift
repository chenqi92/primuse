import AVFoundation
#if os(macOS)
import AppKit
import CoreAudio
#endif
import Foundation
import PrimuseKit

extension AudioEngine {
    /// Stops local playback, tears down the audio graph, and on macOS immediately
    /// releases exclusive output and restores mixable hardware physical formats so
    /// external players (`ApplicationMusicPlayer`, `AVPlayer` for Radio/MV/system
    /// audio, or DLNA Casting) can open the output device without waiting for the
    /// 2-second idle release grace window.
    func releaseHardwareForExternalPlayback() {
        stopPlayback()
        #if os(macOS)
        tearDownGraph()
        releaseExclusiveOutput(restoringFormats: true)
        #endif
    }
}

#if os(macOS)
/// Deterministic routing hooks for unit testing macOS output switching without
/// touching live Core Audio hardware. Always `nil` in production.
@MainActor
struct MacOutputRoutingOverride {
    var deviceUID: (AudioDeviceID) -> String? = { AudioOutputDeviceManager.deviceUID(for: $0) }
    var deviceIDForUID: (String) -> AudioDeviceID? = { AudioOutputDeviceManager.deviceID(forUID: $0) }
    var deviceIsAlive: (AudioDeviceID) -> Bool = { AudioEngine.deviceIsAlive($0) }
    var systemDefaultDeviceID: () -> AudioDeviceID? = { AudioEngine.systemDefaultOutputDeviceID() }
    var isAirPlay: (AudioDeviceID) -> Bool = { AudioEngine.isAirPlayOutput(deviceID: $0) }
    var isSystemManagedWireless: (AudioDeviceID) -> Bool = { AudioEngine.isSystemManagedWirelessOutput(deviceID: $0) }
    var nominalSampleRate: (AudioDeviceID) -> Double = { AudioEngine.nominalSampleRate(deviceID: $0) }
    var applyOutputDevice: ((AudioDeviceID, AVAudioEngine) throws -> Void)? = nil
}

extension AudioEngine {
    static let followsSystemKey = "primuse_output_follows_system"
    static let outputDeviceUIDKey = "primuse_output_device_uid"

    var hardwareOutputDeviceID: AudioDeviceID? {
        if !followsSystemOutput {
            if let selectedOutputDeviceID { return selectedOutputDeviceID }
            if let exclusiveOutputDeviceID { return exclusiveOutputDeviceID }
            if let override = macOutputRoutingOverride { return override.systemDefaultDeviceID() }
            return Self.systemDefaultOutputDeviceID()
        }
        if let exclusiveOutputDeviceID { return exclusiveOutputDeviceID }
        if let override = macOutputRoutingOverride { return override.systemDefaultDeviceID() }
        return Self.systemDefaultOutputDeviceID()
    }

    /// 保存稳定 UID，使用时解析当前 HAL ID；设备拔掉时保留偏好以便重新接入。
    var selectedOutputDeviceID: AudioDeviceID? {
        guard !followsSystemOutput, let selectedOutputDeviceUID else { return nil }
        let id = macOutputRoutingOverride?.deviceIDForUID(selectedOutputDeviceUID)
            ?? AudioOutputDeviceManager.deviceID(forUID: selectedOutputDeviceUID)
        guard let id else { return nil }
        let alive = macOutputRoutingOverride?.deviceIsAlive(id) ?? Self.deviceIsAlive(id)
        return alive ? id : nil
    }

    /// 正独占的设备；跟随系统输出时还包括这一轮独占认定的设备(暂停后放掉了也算)。
    var exclusiveOutputDeviceID: AudioDeviceID? {
        if let held = exclusiveOutputController.heldDeviceID, isOutputDeviceAlive(held) {
            return held
        }
        if followsSystemOutput,
           let session = exclusiveSessionDeviceID,
           isOutputDeviceAlive(session) {
            return session
        }
        return nil
    }

    func isOutputDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
        macOutputRoutingOverride?.deviceIsAlive(deviceID) ?? Self.deviceIsAlive(deviceID)
    }

    nonisolated static func removeSystemDefaultOutputListener(
        _ listener: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
        )
    }

    var macRemoteCommandRouteFields: [String] {
        let outputLabel: String
        if usesAirPlaySampleBufferBackend {
            outputLabel = selectedOutputDeviceUID ?? "airplay"
        } else if let deviceID = effectiveOutputDeviceID {
            let uid = macOutputRoutingOverride?.deviceUID(deviceID)
                ?? AudioOutputDeviceManager.deviceUID(for: deviceID)
            outputLabel = uid.map { "\($0)#\(deviceID)" } ?? "device#\(deviceID)"
        } else {
            outputLabel = followsSystemOutput ? "system" : (selectedOutputDeviceUID ?? "none")
        }
        return [
            "app=\(NSApp?.isActive == true ? "active" : "inactive")",
            "output=\(outputLabel)",
            "directHAL=\(isDirectHALActive)",
        ]
    }

    var isTargetOutputRouteAirPlay: Bool {
        guard let deviceID = effectiveOutputDeviceID else { return false }
        if let override = macOutputRoutingOverride { return override.isAirPlay(deviceID) }
        return Self.isAirPlayOutput(deviceID: deviceID)
    }

    func isSystemManagedWirelessOutput(forDeviceID deviceID: AudioDeviceID) -> Bool {
        if let override = macOutputRoutingOverride { return override.isSystemManagedWireless(deviceID) }
        return Self.isSystemManagedWirelessOutput(deviceID: deviceID)
    }

    func nominalSampleRate(forDeviceID deviceID: AudioDeviceID) -> Double {
        if let override = macOutputRoutingOverride { return override.nominalSampleRate(deviceID) }
        return Self.nominalSampleRate(deviceID: deviceID)
    }

    func applyOutputDeviceForGraph(_ deviceID: AudioDeviceID, to engine: AVAudioEngine) throws {
        if let applyOverride = macOutputRoutingOverride?.applyOutputDevice {
            try applyOverride(deviceID, engine)
            return
        }
        try Self.applyOutputDevice(deviceID, to: engine)
    }

    func ownsAirPlayRouteConfigurationChange(from graph: AudioEngineGraphToken?) -> Bool {
        guard graph == nil, usesAirPlaySampleBufferBackend, pendingAirPlayRouteConfigurationChange else {
            return false
        }
        pendingAirPlayRouteConfigurationChange = false
        return true
    }

    /// 先停止旧图，再在新输出单元上绑定目标设备。重建前按目标 `deviceID`
    /// 解析路由属性，并在目标不支持当前 DoP 或 >384 kHz 格式时优雅降级而非回滚。
    func replaceOutputGraph(
        deviceID: AudioDeviceID,
        targetSelection: (followsSystem: Bool, deviceUID: String?)? = nil
    ) throws {
        let alreadyOnTarget = currentOutputDeviceID == deviceID
            || (usesAirPlaySampleBufferBackend && effectiveOutputDeviceID == deviceID)
        if isSetUp, alreadyOnTarget {
            if let targetSelection {
                setOutputSelectionState(
                    followsSystem: targetSelection.followsSystem,
                    deviceUID: targetSelection.deviceUID
                )
                if usesAirPlaySampleBufferBackend {
                    syncAirPlaySampleBufferOutputDevice()
                }
            }
            return
        }

        clearCoreAudioDirectFallback()
        let shouldHoldExclusive = exclusiveOutputRequested && isPlaying
        let previousDevice = hardwareOutputDeviceID
        let previousSelection = (followsSystem: followsSystemOutput, deviceUID: selectedOutputDeviceUID)
        let previousUsesDSDCarrier = usesDSDCarrier
        let previousDirectSourceFormat = directSourceFormat

        tearDownGraph()
        if exclusiveOutputController.heldDeviceID != deviceID {
            releaseExclusiveOutput(restoringFormats: true)
        }
        if shouldHoldExclusive { claimExclusiveOutputForRouting(deviceID: deviceID) }

        if let targetSelection {
            setOutputSelectionState(
                followsSystem: targetSelection.followsSystem,
                deviceUID: targetSelection.deviceUID
            )
        }
        pendingGraphOutputDeviceID = deviceID

        var downgradedHighRateOrDoP = false
        let targetIsWireless = isSystemManagedWirelessOutput(forDeviceID: deviceID)
        if usesDSDCarrier && targetIsWireless {
            setUsesDSDCarrier(false)
            directSourceFormat = nil
            downgradedHighRateOrDoP = true
        } else if let rate = directSourceFormat?.sampleRate,
                  rate > DirectPCMOutputSampleRatePolicy.maximumSampleRate,
                  targetIsWireless {
            directSourceFormat = nil
            downgradedHighRateOrDoP = true
        }

        var switchSucceeded = false
        defer {
            pendingGraphOutputDeviceID = nil
            if switchSucceeded {
                if usesAirPlaySampleBufferBackend {
                    pendingAirPlayRouteConfigurationChange = true
                    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: nil)
                } else if engine != nil || usesCoreAudioDirectBackend {
                    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
                }
            }
        }

        do {
            try setUp()
        } catch {
            let canDowngrade = usesDSDCarrier || directSourceFormat != nil
            guard canDowngrade else {
                rollbackOutputGraph(
                    previousDevice: previousDevice,
                    previousSelection: previousSelection,
                    previousUsesDSDCarrier: previousUsesDSDCarrier,
                    previousDirectSourceFormat: previousDirectSourceFormat
                )
                throw error
            }
            tearDownGraph()
            clearCoreAudioDirectFallback()
            if exclusiveOutputController.hasNonMixableOverride {
                exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: false)
            }
            setUsesDSDCarrier(false)
            directSourceFormat = nil
            downgradedHighRateOrDoP = true
            do {
                try setUp()
            } catch let fallbackError {
                rollbackOutputGraph(
                    previousDevice: previousDevice,
                    previousSelection: previousSelection,
                    previousUsesDSDCarrier: previousUsesDSDCarrier,
                    previousDirectSourceFormat: previousDirectSourceFormat
                )
                throw fallbackError
            }
        }

        if downgradedHighRateOrDoP {
            markHardwareConfigurationChanged()
        } else {
            hardwareConfigurationRecoveryState.graphRebuiltSuccessfully()
        }
        switchSucceeded = true
    }

    private func rollbackOutputGraph(
        previousDevice: AudioDeviceID?,
        previousSelection: (followsSystem: Bool, deviceUID: String?),
        previousUsesDSDCarrier: Bool,
        previousDirectSourceFormat: AVAudioFormat?
    ) {
        releaseExclusiveOutput(restoringFormats: true)
        setOutputSelectionState(
            followsSystem: previousSelection.followsSystem,
            deviceUID: previousSelection.deviceUID
        )
        setUsesDSDCarrier(previousUsesDSDCarrier)
        directSourceFormat = previousDirectSourceFormat
        pendingGraphOutputDeviceID = previousDevice
        try? setUp()
    }

    /// 把这个 app 的音频输出切到指定的 Core Audio 设备。系统默认输出
    /// 不变 —— 这只影响 Primuse 自己。设备 ID 来自 AudioOutputDeviceManager,
    /// 通常对应内置扬声器、AirPlay 接收器(HomePod / Apple TV)、蓝牙
    /// 耳机等。设备拔掉后会自动回退到系统默认。
    func setOutputDevice(deviceID: AudioDeviceID) throws {
        let resolvedUID = macOutputRoutingOverride?.deviceUID(deviceID)
            ?? AudioOutputDeviceManager.deviceUID(for: deviceID)
        let resolvedID = resolvedUID.flatMap { uid in
            macOutputRoutingOverride?.deviceIDForUID(uid) ?? AudioOutputDeviceManager.deviceID(forUID: uid)
        }
        let alive = macOutputRoutingOverride?.deviceIsAlive(deviceID) ?? Self.deviceIsAlive(deviceID)
        guard let uid = resolvedUID, resolvedID == deviceID, alive else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError))
        }
        try replaceOutputGraph(deviceID: deviceID, targetSelection: (followsSystem: false, deviceUID: uid))
        outputDefaults.set(uid, forKey: Self.outputDeviceUIDKey)
        outputDefaults.set(false, forKey: Self.followsSystemKey)
        refreshObservedOutputSampleRate(event: "selected")
        NotificationCenter.default.post(name: .primuseAudioOutputSelectionDidChange, object: nil)
    }

    /// 让 Primuse 回到「跟随系统默认输出」—— 用户之前用 picker 钉死过某台设备
    /// (applyDevice 把 CurrentDevice 设成了具体 id)后, 点「跟随系统」把 output
    /// unit 重新指向**当前系统默认输出设备的真实 id**。
    ///
    /// ⚠️ 不能把 CurrentDevice 设成 kAudioObjectUnknown(0): 那不是「跟随默认」,
    /// 而是让 AUHAL 失去有效设备, engine 启动直接报 -10875、所有播放失败。
    func followSystemOutput() throws {
        let defaultID = macOutputRoutingOverride?.systemDefaultDeviceID() ?? Self.systemDefaultOutputDeviceID()
        guard let defaultID else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError))
        }
        try replaceOutputGraph(deviceID: defaultID, targetSelection: (followsSystem: true, deviceUID: nil))
        outputDefaults.set(true, forKey: Self.followsSystemKey)
        outputDefaults.removeObject(forKey: Self.outputDeviceUIDKey)
        refreshObservedOutputSampleRate(event: "followSystem")
        NotificationCenter.default.post(name: .primuseAudioOutputSelectionDidChange, object: nil)
    }

    /// HAL 可能在拔插时临时回退，偏好与正在运行的图必须重新对齐。
    func refreshOutputRouting() {
        let heldDisconnected = exclusiveOutputController.heldDeviceID.map { !isOutputDeviceAlive($0) } == true
        let sessionDisconnected = exclusiveSessionDeviceID.map { !isOutputDeviceAlive($0) } == true
        if heldDisconnected || sessionDisconnected {
            releaseExclusiveOutput(restoringFormats: true)
            exclusiveSessionDeviceID = nil
        }
        refreshObservedOutputSampleRate(event: "routingRefresh")
        guard (engine != nil || usesCoreAudioDirectBackend), let deviceID = hardwareOutputDeviceID,
              currentOutputDeviceID != deviceID else { return }
        do {
            try replaceOutputGraph(deviceID: deviceID)
            NotificationCenter.default.post(name: .primuseAudioOutputSelectionDidChange, object: nil)
        } catch {
            plog("⚠️ Could not restore output device=\(deviceID): \(error.localizedDescription)")
        }
    }
}
#endif
