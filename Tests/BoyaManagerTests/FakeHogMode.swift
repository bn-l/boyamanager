@testable import BoyaManager
import CoreAudio

/// Core Audio's hog-mode rules, played straight from the `AudioHardware.h`
/// comment: a toggle takes a free device, releases the caller's own, and leaves
/// one held by anybody else alone. A reservation that toggles twice, or toggles
/// a device it does not hold, ends with the input in the wrong hands here —
/// exactly as it would on a Mac — rather than passing because a mock recorded
/// the call it expected.
@MainActor
final class FakeHogMode: HogModeControl {
    static let ourPID: pid_t = 4_242
    static let otherPID: pid_t = 777
    static let receiverID: AudioObjectID = 120

    /// Every device Core Audio knows and who holds it. Unplugging the receiver
    /// removes its entry, and the hold goes with it.
    var owners: [AudioObjectID: pid_t] = [receiverID: HogMode.nobody]
    /// Which of them is the receiver's input.
    var receiver: AudioObjectID? = receiverID
    var inUse = false
    /// The next toggle fails with this status and changes nothing.
    var failNextToggle: OSStatus?
    /// Another process takes the device between the caller's look and its
    /// toggle.
    var stealBeforeNextToggle: pid_t?
    private(set) var toggles = 0
    private(set) var reads = 0

    func receiverInput() -> AudioObjectID? {
        guard let receiver, owners[receiver] != nil else { return nil }
        return receiver
    }

    func owner(of device: AudioObjectID) throws(HALError) -> pid_t {
        reads += 1
        guard let owner = owners[device] else {
            throw HALError(operation: .readOwner, status: kAudioHardwareBadObjectError)
        }
        return owner
    }

    func toggle(_ device: AudioObjectID) throws(HALError) -> pid_t {
        toggles += 1
        if let status = failNextToggle {
            failNextToggle = nil
            throw HALError(operation: .toggle, status: status)
        }
        guard var owner = owners[device] else {
            throw HALError(operation: .toggle, status: kAudioHardwareBadObjectError)
        }
        if let thief = stealBeforeNextToggle {
            stealBeforeNextToggle = nil
            owner = thief
        }
        switch owner {
        case HogMode.nobody: owner = Self.ourPID
        case Self.ourPID: owner = HogMode.nobody
        default: break
        }
        owners[device] = owner
        return owner
    }

    func isInUse(_: AudioObjectID) -> Bool { inUse }
}
