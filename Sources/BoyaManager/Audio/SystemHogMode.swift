import CoreAudio
import Foundation
import OSLog

private let logger = Logger(subsystem: BoyaLog.subsystem, category: "Audio")

/// `HogModeControl` against the real HAL. Every call is a synchronous property
/// read or write through coreaudiod, which takes well under a millisecond.
struct SystemHogMode: HogModeControl {
    /// A USB audio device's model UID is `<product>:<VID>:<PID>` in upper-case
    /// hex — `BOYA mini 2:2F05:003B` for the receiver, measured 13 Dec 2026 —
    /// so it names the receiver without leaning on its product string.
    private static let modelSuffix = String(format: ":%04X:%04X", BoyaDevice.vendorID, BoyaDevice.productID)

    func receiverInput() -> AudioObjectID? {
        let devices = Self.devices()
        let match = devices.first { device in
            Self.uint32(kAudioDevicePropertyTransportType, of: device) == kAudioDeviceTransportTypeUSB
                && Self.string(kAudioDevicePropertyModelUID, of: device)?.hasSuffix(Self.modelSuffix) == true
                && Self.hasInput(device)
        }
        if match == nil {
            let seen = devices.map { Self.string(kAudioDevicePropertyModelUID, of: $0) ?? "?" }
            logger.debug("No input with a model UID ending \(Self.modelSuffix, privacy: .public) among \(seen, privacy: .public)")
        }
        return match
    }

    func owner(of device: AudioObjectID) throws(HALError) -> pid_t {
        var address = Self.address(kAudioDevicePropertyHogMode)
        var owner = HogMode.nobody
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &owner)
        guard status == noErr else { throw HALError(operation: .readOwner, status: status) }
        return owner
    }

    func toggle(_ device: AudioObjectID) throws(HALError) -> pid_t {
        var address = Self.address(kAudioDevicePropertyHogMode)
        // Ignored by the HAL. Nor does it write the new owner back into this
        // buffer: after a release it still holds our pid, which read as "the
        // toggle had no effect" on every release (21 Dec 2026). The owner has to
        // be read again — the write is synchronous, so the read sees it.
        var ignored = getpid()
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<pid_t>.size), &ignored)
        guard status == noErr else { throw HALError(operation: .toggle, status: status) }
        return try owner(of: device)
    }

    func isInUse(_ device: AudioObjectID) -> Bool {
        Self.uint32(kAudioDevicePropertyDeviceIsRunningSomewhere, of: device) != 0
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func devices() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
        guard sizeStatus == noErr else {
            logger.error("Listing audio devices failed: \(sizeStatus.fourCharacterCode, privacy: .public)")
            return []
        }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices)
        guard status == noErr else {
            logger.error("Listing audio devices failed: \(status.fourCharacterCode, privacy: .public)")
            return []
        }
        return Array(devices.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func hasInput(_ device: AudioObjectID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func uint32(_ selector: AudioObjectPropertySelector, of device: AudioObjectID) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// CFString properties come back retained; the caller owns them.
    private static func string(_ selector: AudioObjectPropertySelector, of device: AudioObjectID) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
