import CoreAudio
import Foundation
import Synchronization

public enum DeviceTransport: String, Codable, Sendable {
    case builtIn, usb, bluetooth, bluetoothLE, hdmi, displayPort, airPlay, aggregate, virtual,
         thunderbolt, pci, fireWire, avb, unknown

    init(code: UInt32) {
        switch code {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypeAggregate: self = .aggregate
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
        case kAudioDeviceTransportTypePCI: self = .pci
        case kAudioDeviceTransportTypeFireWire: self = .fireWire
        case kAudioDeviceTransportTypeAVB: self = .avb
        default: self = .unknown
        }
    }

    public var isWireless: Bool { self == .bluetooth || self == .bluetoothLE || self == .airPlay }
}

public struct AudioDeviceInfo: Codable, Sendable, Hashable {
    public let id: UInt32
    /// Stable across reconnects and reboots — always route by UID, never by `id`.
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let transport: DeviceTransport
    public let outputChannels: Int
    public let sampleRate: Double
    public let isDefaultOutput: Bool
    /// Aggregate / Multi-Output devices fan audio out to several sub-devices.
    public let isAggregate: Bool
    /// Output safety-offset + device latency in frames, for display / diagnostics.
    public let latencyFrames: Int
}

/// Discovers output devices through the Core Audio HAL and publishes hot-plug changes.
public final class DeviceManager: @unchecked Sendable {
    public let queue = DispatchQueue(label: "audiosplit.devices")
    private let current = Mutex<[AudioDeviceInfo]>([])
    private let observers = Mutex<[@Sendable ([AudioDeviceInfo]) -> Void]>([])
    private var started = false

    public init() {
        current.withLock { $0 = Self.enumerateOutputDevices() }
    }

    public var outputDevices: [AudioDeviceInfo] { current.withLock { $0 } }

    public func device(uid: String) -> AudioDeviceInfo? { outputDevices.first { $0.uid == uid } }

    public func addObserver(_ handler: @escaping @Sendable ([AudioDeviceInfo]) -> Void) {
        observers.withLock { $0.append(handler) }
    }

    /// Installs HAL listeners for device list / default-device changes.
    public func start() {
        guard !started else { return }
        started = true
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(system, &addr, queue) { [weak self] _, _ in
                self?.refresh()
            }
        }
    }

    /// Re-enumerates and notifies observers if anything changed.
    public func refresh() {
        let list = Self.enumerateOutputDevices()
        let changed = current.withLock { old -> Bool in
            guard old != list else { return false }
            old = list
            return true
        }
        guard changed else { return }
        for handler in observers.withLock({ $0 }) { handler(list) }
    }

    // MARK: HAL enumeration

    public static func enumerateOutputDevices() -> [AudioDeviceInfo] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let defaultID: AudioDeviceID = HAL.get(system, kAudioHardwarePropertyDefaultOutputDevice, default: 0)
        return HAL.deviceIDs().compactMap { id -> AudioDeviceInfo? in
            let channels = HAL.outputChannelCount(id)
            guard channels > 0 else { return nil }
            let hidden: UInt32 = HAL.get(id, kAudioDevicePropertyIsHidden, default: 0)
            guard hidden == 0 else { return nil }
            let alive: UInt32 = HAL.get(id, kAudioDevicePropertyDeviceIsAlive, default: 1)
            guard alive != 0, let uid = HAL.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let transportCode: UInt32 = HAL.get(id, kAudioDevicePropertyTransportType, default: 0)
            let classID: AudioClassID = HAL.get(id, kAudioObjectPropertyClass, default: 0)
            // AVAudioEngine/Core Audio create private aggregates (CADefaultDeviceAggregate-<pid>-n) while
            // engines run; they are implementation details, never user-selectable outputs.
            if classID == kAudioAggregateDeviceClassID, HAL.isPrivateAggregate(id) { return nil }
            if uid.hasPrefix("CADefaultDeviceAggregate") { return nil }
            let outScope = kAudioDevicePropertyScopeOutput
            let latency: UInt32 = HAL.get(id, kAudioDevicePropertyLatency, scope: outScope, default: 0)
            let safety: UInt32 = HAL.get(id, kAudioDevicePropertySafetyOffset, scope: outScope, default: 0)
            let transport = DeviceTransport(code: transportCode)
            return AudioDeviceInfo(
                id: id,
                uid: uid,
                name: HAL.string(id, kAudioObjectPropertyName) ?? "Unknown device",
                manufacturer: HAL.string(id, kAudioObjectPropertyManufacturer) ?? "",
                transport: transport,
                outputChannels: channels,
                sampleRate: HAL.get(id, kAudioDevicePropertyNominalSampleRate, default: Float64(0)),
                isDefaultOutput: id == defaultID,
                isAggregate: classID == kAudioAggregateDeviceClassID || transport == .aggregate,
                latencyFrames: Int(latency + safety)
            )
        }
    }
}

/// Thin wrappers over AudioObjectGetPropertyData.
enum HAL {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default fallback: T) -> T {
        var addr = address(selector, scope)
        guard AudioObjectHasProperty(object, &addr) else { return fallback }
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? value : fallback
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &ref) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    static func isPrivateAggregate(_ id: AudioObjectID) -> Bool {
        var addr = address(kAudioAggregateDevicePropertyComposition)
        guard AudioObjectHasProperty(id, &addr) else { return false }
        var ref: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        let status = withUnsafeMutablePointer(to: &ref) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0) }
        guard status == noErr, let dict = ref?.takeRetainedValue() as? [String: Any] else { return false }
        return (dict[kAudioAggregateDeviceIsPrivateKey] as? NSNumber)?.boolValue == true
    }

    static func deviceIDs() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
