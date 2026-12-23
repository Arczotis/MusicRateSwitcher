import CoreAudio
import Foundation

public struct AudioOutputDevice: Identifiable, Equatable, Sendable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
    public let sampleRate: Double
    public let supportedRates: [Double]
    public let bitDepth: Int?
    public let supportedBitDepths: [Int]
    public let isDefault: Bool

    public init(
        id: AudioObjectID,
        uid: String,
        name: String,
        sampleRate: Double,
        supportedRates: [Double],
        bitDepth: Int? = nil,
        supportedBitDepths: [Int] = [],
        isDefault: Bool
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.supportedRates = supportedRates
        self.bitDepth = bitDepth
        self.supportedBitDepths = supportedBitDepths
        self.isDefault = isDefault
    }
}

public enum SampleRateSwitchResult: Equatable, Sendable {
    case unchanged(AudioOutputDevice, Double)
    case changed(AudioOutputDevice, requested: Double, applied: Double)
    case failed(String)
}

public enum OutputFormatSwitchResult: Equatable, Sendable {
    case unchanged(AudioOutputDevice, rate: Double, bitDepth: Int?)
    case changed(AudioOutputDevice, rate: Double, bitDepth: Int?)
    /// The nominal sample rate reached its target, but the physical bit depth could not be applied.
    case bitDepthFailed(AudioOutputDevice, rate: Double, requestedBitDepth: Int, message: String)
    case failed(String)
}

private enum BitDepthApplyResult {
    case changed(Bool)
    case failed(String)
}

private struct StreamBitDepthChange {
    let streamID: AudioObjectID
    let target: AudioStreamBasicDescription
}

public final class CoreAudioController {
    public var onDevicesChanged: (([AudioOutputDevice]) -> Void)?

    private let queue = DispatchQueue(label: "io.github.music-rate-switcher.core-audio", qos: .userInitiated)
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)

    public init() {
        installListeners()
    }

    deinit { removeListeners() }

    public func outputDevices() -> [AudioOutputDevice] {
        let defaultID = defaultOutputDeviceID()
        return allDeviceIDs()
            .filter(hasOutputStreams)
            .compactMap { makeDevice(id: $0, defaultID: defaultID) }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    public func selectedDevice(uid: String?) -> AudioOutputDevice? {
        let devices = outputDevices()
        if let uid, let selected = devices.first(where: { $0.uid == uid }) { return selected }
        return devices.first(where: \.isDefault)
    }

    public func switchSampleRate(
        sourceRate: Double,
        deviceUID: String?,
        completion: @escaping (SampleRateSwitchResult) -> Void
    ) {
        switchFormat(sourceRate: sourceRate, targetBitDepth: nil, deviceUID: deviceUID) { result in
            switch result {
            case .unchanged(let device, let rate, _):
                completion(.unchanged(device, rate))
            case .changed(let device, let rate, _), .bitDepthFailed(let device, let rate, _, _):
                completion(.changed(device, requested: sourceRate, applied: rate))
            case .failed(let message):
                completion(.failed(message))
            }
        }
    }

    /// Switches the nominal sample rate first, then writes `targetBitDepth` to the physical format
    /// of each output stream. Passing `nil` for `targetBitDepth` leaves physical bit depth unchanged.
    public func switchFormat(
        sourceRate: Double,
        targetBitDepth: Int?,
        deviceUID: String?,
        completion: @escaping (OutputFormatSwitchResult) -> Void
    ) {
        queue.async {
            guard let device = self.selectedDevice(uid: deviceUID) else {
                return self.finish(.failed("找不到可用的音频输出设备"), completion)
            }
            guard let targetRate = SampleRateMatcher.bestRate(for: sourceRate, supported: device.supportedRates) else {
                return self.finish(.failed("设备 \(device.name) 没有报告可用采样率"), completion)
            }

            var didChange = false
            if abs(device.sampleRate - targetRate) >= 0.5 {
                if let message = self.setNominalSampleRate(targetRate, on: device) {
                    return self.finish(.failed(message), completion)
                }
                didChange = true
            }

            if let bitDepth = targetBitDepth, bitDepth > 0 {
                switch self.setPhysicalBitDepth(bitDepth, sampleRate: targetRate, device: device) {
                case .changed(let bitChanged):
                    didChange = didChange || bitChanged
                case .failed(let message):
                    let refreshed = self.makeDevice(id: device.id, defaultID: self.defaultOutputDeviceID()) ?? device
                    let appliedRate = self.nominalSampleRate(device.id) ?? targetRate
                    Diagnostics.shared.warning("输出设备 \(device.name) 位深设置未生效：\(message)")
                    return self.finish(
                        .bitDepthFailed(refreshed, rate: appliedRate, requestedBitDepth: bitDepth, message: message),
                        completion
                    )
                }
            }

            let refreshed = self.makeDevice(id: device.id, defaultID: self.defaultOutputDeviceID()) ?? device
            let appliedRate = self.nominalSampleRate(device.id) ?? targetRate
            if didChange {
                let beforeDepth = device.bitDepth.map { "\($0)-bit" } ?? "未知位深"
                let afterDepth = refreshed.bitDepth.map { "\($0)-bit" } ?? "未知位深"
                Diagnostics.shared.info(
                    "输出设备 \(device.name)：\(SourceAudioFormat.formatRate(device.sampleRate)) / \(beforeDepth) → \(SourceAudioFormat.formatRate(appliedRate)) / \(afterDepth)"
                )
                self.finish(.changed(refreshed, rate: appliedRate, bitDepth: refreshed.bitDepth), completion)
            } else {
                self.finish(.unchanged(refreshed, rate: appliedRate, bitDepth: refreshed.bitDepth), completion)
            }
        }
    }

    public func refresh() {
        queue.async { self.notifyDevicesChanged() }
    }

    /// Returns whether the given process currently has at least one active
    /// Core Audio output stream. This uses the public Audio Process object API
    /// available on macOS 14.2 and later.
    public var supportsProcessOutputActivity: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    public func processOutputActivity(_ pid: pid_t) -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var queriedPID = pid
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let translateStatus = withUnsafePointer(to: &queriedPID) { qualifier in
            AudioObjectGetPropertyData(
                systemObject,
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                qualifier,
                &size,
                &processObject
            )
        }
        guard translateStatus == noErr, processObject != kAudioObjectUnknown else { return false }

        address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRunning: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(processObject, &address, 0, nil, &size, &isRunning) == noErr
            && isRunning != 0
    }

    public func isProcessProducingOutput(_ pid: pid_t) -> Bool {
        processOutputActivity(pid) ?? false
    }

    private func finish<T>(
        _ result: T,
        _ completion: @escaping (T) -> Void
    ) {
        DispatchQueue.main.async { completion(result) }
    }

    private func allDeviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = ids.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, buffer.baseAddress!)
        }
        return status == noErr ? ids : []
    }

    private func defaultOutputDeviceID() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &id)
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    private func hasOutputStreams(_ id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private func makeDevice(id: AudioObjectID, defaultID: AudioObjectID?) -> AudioOutputDevice? {
        guard
            let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
            let name = stringProperty(id, selector: kAudioObjectPropertyName),
            let rate = nominalSampleRate(id)
        else { return nil }
        let streamIDs = outputStreamIDs(id)
        let physicalFormats = streamIDs.compactMap { physicalFormat($0) }
        var commonBitDepths: Set<Int>?
        for streamID in streamIDs {
            let bits = Set(PhysicalFormatMatcher.supportedBitDepths(in: availablePhysicalOptions(streamID)))
            guard !bits.isEmpty else { continue }
            commonBitDepths = commonBitDepths.map { $0.intersection(bits) } ?? bits
        }
        return AudioOutputDevice(
            id: id,
            uid: uid,
            name: name,
            sampleRate: rate,
            supportedRates: availableSampleRates(id),
            bitDepth: physicalFormats.first.map { Int($0.mBitsPerChannel) },
            supportedBitDepths: commonBitDepths?.sorted() ?? [],
            isDefault: id == defaultID
        )
    }

    private func setNominalSampleRate(_ target: Double, on device: AudioOutputDevice) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        let settableStatus = AudioObjectIsPropertySettable(device.id, &address, &settable)
        guard settableStatus == noErr, settable.boolValue else {
            return "设备 \(device.name) 不允许修改采样率"
        }

        var mutableTarget = target
        let status = AudioObjectSetPropertyData(
            device.id,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Double>.size),
            &mutableTarget
        )
        guard status == noErr else {
            return "切换 \(device.name) 失败（Core Audio \(Self.fourCC(status))）"
        }

        let applied = waitForSampleRate(target, on: device.id, timeout: 1.6)
            ?? nominalSampleRate(device.id)
            ?? device.sampleRate
        guard abs(applied - target) < 0.5 else {
            return "设备没有应用请求的采样率（当前 \(SourceAudioFormat.formatRate(applied))）"
        }
        return nil
    }

    private func setPhysicalBitDepth(
        _ bitDepth: Int,
        sampleRate: Double,
        device: AudioOutputDevice
    ) -> BitDepthApplyResult {
        let streamIDs = outputStreamIDs(device.id)
        guard !streamIDs.isEmpty else { return .failed("设备 \(device.name) 没有输出音频流") }

        // Preflight every stream so an unsupported bit depth never half-switches a multi-stream device.
        var changes: [StreamBitDepthChange] = []
        for streamID in streamIDs {
            guard let current = physicalFormat(streamID) else {
                return .failed("无法读取 \(device.name) 的当前物理格式")
            }
            guard Int(current.mBitsPerChannel) != bitDepth else { continue }

            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var settable = DarwinBoolean(false)
            let settableStatus = AudioObjectIsPropertySettable(streamID, &address, &settable)
            guard settableStatus == noErr, settable.boolValue else {
                return .failed("设备 \(device.name) 的音频流不允许修改位深")
            }

            let ranges = availablePhysicalFormats(streamID)
            let options = ranges.map { physicalOption($0) }
            let supportedBits = PhysicalFormatMatcher.supportedBitDepths(in: options)
            guard let index = PhysicalFormatMatcher.bestIndex(
                in: options,
                sampleRate: sampleRate,
                bitDepth: bitDepth,
                current: physicalOption(current)
            ) else {
                let availableText = supportedBits.isEmpty
                    ? "未报告可用位深"
                    : "可用 \(supportedBits.map(String.init).joined(separator: "/"))-bit"
                return .failed("设备 \(device.name) 不支持 \(bitDepth)-bit（\(availableText)）")
            }

            var target = ranges[index].mFormat
            target.mSampleRate = sampleRate
            changes.append(StreamBitDepthChange(streamID: streamID, target: target))
        }

        guard !changes.isEmpty else { return .changed(false) }
        for change in changes {
            var target = change.target
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectSetPropertyData(
                change.streamID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                &target
            )
            guard status == noErr else {
                return .failed("切换 \(device.name) 位深失败（Core Audio \(Self.fourCC(status))）")
            }
            guard waitForPhysicalBitDepth(bitDepth, sampleRate: sampleRate, streamID: change.streamID, timeout: 1.6) else {
                let actual = physicalFormat(change.streamID).map { "\($0.mBitsPerChannel)-bit" } ?? "未知"
                return .failed("设备 \(device.name) 没有应用 \(bitDepth)-bit（当前 \(actual)）")
            }
        }
        return .changed(true)
    }

    private func outputStreamIDs(_ deviceID: AudioObjectID) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard !ids.isEmpty else { return [] }
        let status = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? ids : []
    }

    private func physicalFormat(_ streamID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyPhysicalFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func availablePhysicalFormats(_ streamID: AudioObjectID) -> [AudioStreamRangedDescription] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let stride = MemoryLayout<AudioStreamRangedDescription>.stride
        guard AudioObjectGetPropertyDataSize(streamID, &address, 0, nil, &size) == noErr, Int(size) >= stride else { return [] }
        var values = [AudioStreamRangedDescription](
            repeating: AudioStreamRangedDescription(),
            count: Int(size) / stride
        )
        let status = values.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(streamID, &address, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? values : []
    }

    private func availablePhysicalOptions(_ streamID: AudioObjectID) -> [PhysicalFormatOption] {
        availablePhysicalFormats(streamID).map { physicalOption($0) }
    }

    private func physicalOption(_ ranged: AudioStreamRangedDescription) -> PhysicalFormatOption {
        let format = ranged.mFormat
        // mSampleRate == 0 (kAudioStreamAnyRate) means the format covers mSampleRateRange.
        let minRate = format.mSampleRate > 0 ? format.mSampleRate : ranged.mSampleRateRange.mMinimum
        let maxRate = format.mSampleRate > 0 ? format.mSampleRate : ranged.mSampleRateRange.mMaximum
        return PhysicalFormatOption(
            minimumSampleRate: minRate,
            maximumSampleRate: maxRate,
            bitDepth: Int(format.mBitsPerChannel),
            channels: Int(format.mChannelsPerFrame),
            formatID: format.mFormatID,
            formatFlags: format.mFormatFlags
        )
    }

    private func physicalOption(_ format: AudioStreamBasicDescription) -> PhysicalFormatOption {
        PhysicalFormatOption(
            minimumSampleRate: format.mSampleRate,
            maximumSampleRate: format.mSampleRate,
            bitDepth: Int(format.mBitsPerChannel),
            channels: Int(format.mChannelsPerFrame),
            formatID: format.mFormatID,
            formatFlags: format.mFormatFlags
        )
    }

    private func waitForPhysicalBitDepth(
        _ bitDepth: Int,
        sampleRate: Double,
        streamID: AudioObjectID,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            Thread.sleep(forTimeInterval: 0.06)
            if let current = physicalFormat(streamID),
               Int(current.mBitsPerChannel) == bitDepth,
               abs(current.mSampleRate - sampleRate) < 0.5 {
                return true
            }
        } while Date() < deadline
        return false
    }

    private func nominalSampleRate(_ id: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = 0.0
        var size = UInt32(MemoryLayout<Double>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func waitForSampleRate(_ target: Double, on id: AudioObjectID, timeout: TimeInterval) -> Double? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            Thread.sleep(forTimeInterval: 0.08)
            if let current = nominalSampleRate(id), abs(current - target) < 0.5 { return current }
        } while Date() < deadline
        return nil
    }

    private func availableSampleRates(_ id: AudioObjectID) -> [Double] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ranges = [AudioValueRange](
            repeating: AudioValueRange(mMinimum: 0, mMaximum: 0),
            count: Int(size) / MemoryLayout<AudioValueRange>.size
        )
        let status = ranges.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }

        var result = Set<Double>()
        for range in ranges {
            if abs(range.mMinimum - range.mMaximum) < 0.5 {
                result.insert(range.mMinimum)
            } else {
                SampleRateMatcher.commonRates
                    .filter { $0 >= range.mMinimum && $0 <= range.mMaximum }
                    .forEach { result.insert($0) }
                result.insert(range.mMinimum)
                result.insert(range.mMaximum)
            }
        }
        return result.sorted()
    }

    private func stringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeUnretainedValue() as String
    }

    private func installListeners() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.queue.async { self?.notifyDevicesChanged() }
        }
        listenerBlock = block
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(systemObject, &defaultAddress, queue, block)
        AudioObjectAddPropertyListenerBlock(systemObject, &devicesAddress, queue, block)
    }

    private func removeListeners() {
        guard let block = listenerBlock else { return }
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(systemObject, &defaultAddress, queue, block)
        AudioObjectRemovePropertyListenerBlock(systemObject, &devicesAddress, queue, block)
    }

    private func notifyDevicesChanged() {
        let devices = outputDevices()
        DispatchQueue.main.async { self.onDevicesChanged?(devices) }
    }

    private static func fourCC(_ status: OSStatus) -> String {
        let value = UInt32(bitPattern: status)
        let bytes: [UInt8] = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xff) }
        if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) {
            return "'\(String(bytes: bytes, encoding: .ascii) ?? "????")'"
        }
        return "\(status)"
    }
}
