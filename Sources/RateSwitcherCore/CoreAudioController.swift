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

/// The parts of a device that only change when hardware is plugged, unplugged or reconfigured.
/// Reading them takes a dozen round trips to coreaudiod, so they are cached between switches.
private struct DeviceCapabilities {
    let uid: String
    let name: String
    let supportedRates: [Double]
    let streamIDs: [AudioObjectID]
    let supportedBitDepths: [Int]
}

public final class CoreAudioController {
    public var onDevicesChanged: (([AudioOutputDevice]) -> Void)?

    private let queue = DispatchQueue(label: "io.github.music-rate-switcher.core-audio", qos: .userInitiated)
    /// Property notifications that wake a pending switch. Separate from `queue`, which is blocked waiting.
    private let signalQueue = DispatchQueue(label: "io.github.music-rate-switcher.core-audio.signal", qos: .userInitiated)
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private let cacheLock = NSLock()
    private var capabilitiesCache: [AudioObjectID: DeviceCapabilities] = [:]
    /// Devices whose driver ignored a combined rate + bit depth write. Only touched on `queue`.
    private var separateWriteOnlyUIDs: Set<String> = []
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)

    public init() {
        // The first Core Audio call connects to coreaudiod; keep that off the launch path.
        queue.async { self.installListeners() }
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
        let defaultID = defaultOutputDeviceID()
        if let uid, let id = allDeviceIDs().first(where: { capabilities($0)?.uid == uid && hasOutputStreams($0) }) {
            return makeDevice(id: id, defaultID: defaultID)
        }
        return defaultID.flatMap { makeDevice(id: $0, defaultID: defaultID) }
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

    /// Applies the sample rate and, unless `targetBitDepth` is `nil`, the physical bit depth of each
    /// output stream. When both differ they are written together, so the device reconfigures once
    /// instead of twice; drivers that ignore the combined write get the rate first, then the depth.
    public func switchFormat(
        sourceRate: Double,
        targetBitDepth: Int?,
        deviceUID: String?,
        completion: @escaping (OutputFormatSwitchResult) -> Void
    ) {
        queue.async {
            let started = DispatchTime.now()
            guard let device = self.selectedDevice(uid: deviceUID) else {
                return self.finish(.failed("找不到可用的音频输出设备"), completion)
            }
            guard let targetRate = SampleRateMatcher.bestRate(for: sourceRate, supported: device.supportedRates) else {
                return self.finish(.failed("设备 \(device.name) 没有报告可用采样率"), completion)
            }

            var didChange = false
            let needsRate = abs(device.sampleRate - targetRate) >= 0.5
            if needsRate, let bitDepth = targetBitDepth, bitDepth > 0,
               self.applyCombined(bitDepth, sampleRate: targetRate, device: device) {
                didChange = true
            } else if needsRate {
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
                    let appliedRate = refreshed.sampleRate
                    Diagnostics.shared.warning("输出设备 \(device.name) 位深设置未生效：\(message)")
                    return self.finish(
                        .bitDepthFailed(refreshed, rate: appliedRate, requestedBitDepth: bitDepth, message: message),
                        completion
                    )
                }
            }

            let refreshed = self.makeDevice(id: device.id, defaultID: self.defaultOutputDeviceID()) ?? device
            let appliedRate = refreshed.sampleRate
            if didChange {
                let beforeDepth = device.bitDepth.map { "\($0)-bit" } ?? "未知位深"
                let afterDepth = refreshed.bitDepth.map { "\($0)-bit" } ?? "未知位深"
                Diagnostics.shared.info(
                    "输出设备 \(device.name)：\(SourceAudioFormat.formatRate(device.sampleRate)) / \(beforeDepth) → \(SourceAudioFormat.formatRate(appliedRate)) / \(afterDepth)（用时 \((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000) ms）"
                )
                self.finish(.changed(refreshed, rate: appliedRate, bitDepth: refreshed.bitDepth), completion)
            } else {
                self.finish(.unchanged(refreshed, rate: appliedRate, bitDepth: refreshed.bitDepth), completion)
            }
        }
    }

    /// Re-reads every device, capabilities included, and reports the result through `onDevicesChanged`.
    public func refresh() {
        queue.async {
            self.separateWriteOnlyUIDs.removeAll()
            self.invalidateCapabilities()
            self.notifyDevicesChanged()
        }
    }

    /// Whether macOS can tell which processes are sending audio to an output device (14.2 and later).
    public var supportsProcessOutputActivity: Bool { ProcessOutputMonitor.isSupported }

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
        guard let capabilities = capabilities(id), let rate = nominalSampleRate(id) else { return nil }
        return AudioOutputDevice(
            id: id,
            uid: capabilities.uid,
            name: capabilities.name,
            sampleRate: rate,
            supportedRates: capabilities.supportedRates,
            bitDepth: capabilities.streamIDs.lazy.compactMap { self.physicalFormat($0) }.first.map { Int($0.mBitsPerChannel) },
            supportedBitDepths: capabilities.supportedBitDepths,
            isDefault: id == defaultID
        )
    }

    private func capabilities(_ id: AudioObjectID) -> DeviceCapabilities? {
        cacheLock.lock()
        let cached = capabilitiesCache[id]
        cacheLock.unlock()
        if let cached { return cached }

        guard
            let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
            let name = stringProperty(id, selector: kAudioObjectPropertyName)
        else { return nil }
        let streamIDs = outputStreamIDs(id)
        var commonBitDepths: Set<Int>?
        for streamID in streamIDs {
            let bits = Set(PhysicalFormatMatcher.supportedBitDepths(in: availablePhysicalOptions(streamID)))
            guard !bits.isEmpty else { continue }
            commonBitDepths = commonBitDepths.map { $0.intersection(bits) } ?? bits
        }
        let result = DeviceCapabilities(
            uid: uid,
            name: name,
            supportedRates: availableSampleRates(id),
            streamIDs: streamIDs,
            supportedBitDepths: commonBitDepths?.sorted() ?? []
        )
        // A device that is still coming up reports no rates yet; keep asking until it does.
        if !result.supportedRates.isEmpty {
            cacheLock.lock()
            capabilitiesCache[id] = result
            cacheLock.unlock()
        }
        return result
    }

    private func invalidateCapabilities() {
        cacheLock.lock()
        capabilitiesCache.removeAll()
        cacheLock.unlock()
    }

    /// Writes rate and bit depth as one physical format. Returns false, leaving the caller to apply
    /// them separately, when the device cannot take both at once.
    private func applyCombined(_ bitDepth: Int, sampleRate: Double, device: AudioOutputDevice) -> Bool {
        guard !separateWriteOnlyUIDs.contains(device.uid) else { return false }
        let streamIDs = outputStreamIDs(device.id)
        guard streamIDs.count == 1, let streamID = streamIDs.first,
              let current = physicalFormat(streamID), Int(current.mBitsPerChannel) != bitDepth
        else { return false }

        var address = Self.address(kAudioStreamPropertyPhysicalFormat)
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(streamID, &address, &settable) == noErr, settable.boolValue else { return false }
        let ranges = availablePhysicalFormats(streamID)
        guard let index = PhysicalFormatMatcher.bestIndex(
            in: ranges.map { physicalOption($0) },
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            current: physicalOption(current)
        ) else { return false }

        var target = ranges[index].mFormat
        target.mSampleRate = sampleRate
        let applied = writeAndWait(
            object: streamID,
            address: address,
            observing: [(device.id, kAudioDevicePropertyNominalSampleRate)],
            timeout: 1.6,
            write: { AudioObjectSetPropertyData(streamID, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &target) },
            until: {
                guard let rate = self.nominalSampleRate(device.id), abs(rate - sampleRate) < 0.5,
                      let format = self.physicalFormat(streamID) else { return false }
                return Int(format.mBitsPerChannel) == bitDepth && abs(format.mSampleRate - sampleRate) < 0.5
            }
        )
        if applied != .reached {
            separateWriteOnlyUIDs.insert(device.uid)
            Diagnostics.shared.info("设备 \(device.name) 不支持同时写入采样率与位深，改为分步设置")
        }
        return applied == .reached
    }

    private enum WriteOutcome: Equatable {
        case reached
        case timedOut
        case rejected(OSStatus)
    }

    /// Performs `write`, then blocks until `condition` holds. Core Audio applies format changes
    /// asynchronously and announces them, so the wait ends on the notification itself; the short
    /// timed re-check only covers drivers that forget to send one.
    private func writeAndWait(
        object: AudioObjectID,
        address: AudioObjectPropertyAddress,
        observing extra: [(AudioObjectID, AudioObjectPropertySelector)] = [],
        timeout: TimeInterval,
        write: () -> OSStatus,
        until condition: () -> Bool
    ) -> WriteOutcome {
        let changed = DispatchSemaphore(value: 0)
        let block: AudioObjectPropertyListenerBlock = { _, _ in changed.signal() }
        let targets = [(object, address)] + extra.map { ($0.0, Self.address($0.1)) }
        for (id, address) in targets {
            var address = address
            AudioObjectAddPropertyListenerBlock(id, &address, signalQueue, block)
        }
        defer {
            for (id, address) in targets {
                var address = address
                AudioObjectRemovePropertyListenerBlock(id, &address, signalQueue, block)
            }
        }

        let status = write()
        guard status == noErr else { return .rejected(status) }
        let deadline = DispatchTime.now() + timeout
        while !condition() {
            guard DispatchTime.now() < deadline else { return .timedOut }
            _ = changed.wait(timeout: min(.now() + .milliseconds(20), deadline))
        }
        return .reached
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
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
        let outcome = writeAndWait(
            object: device.id,
            address: address,
            timeout: 1.6,
            write: { AudioObjectSetPropertyData(device.id, &address, 0, nil, UInt32(MemoryLayout<Double>.size), &mutableTarget) },
            until: { self.nominalSampleRate(device.id).map { abs($0 - target) < 0.5 } ?? false }
        )
        switch outcome {
        case .reached:
            return nil
        case .rejected(let status):
            return "切换 \(device.name) 失败（Core Audio \(Self.fourCC(status))）"
        case .timedOut:
            let applied = nominalSampleRate(device.id) ?? device.sampleRate
            return "设备没有应用请求的采样率（当前 \(SourceAudioFormat.formatRate(applied))）"
        }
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
            let outcome = writeAndWait(
                object: change.streamID,
                address: address,
                timeout: 1.6,
                write: { AudioObjectSetPropertyData(change.streamID, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &target) },
                until: {
                    guard let current = self.physicalFormat(change.streamID) else { return false }
                    return Int(current.mBitsPerChannel) == bitDepth && abs(current.mSampleRate - sampleRate) < 0.5
                }
            )
            switch outcome {
            case .reached:
                continue
            case .rejected(let status):
                return .failed("切换 \(device.name) 位深失败（Core Audio \(Self.fourCC(status))）")
            case .timedOut:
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
            self?.invalidateCapabilities()
            self?.notifyDevicesChanged()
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
