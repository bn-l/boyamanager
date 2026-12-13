import AppKit
import CoreAudio
import OSLog

private let logger = Logger(subsystem: BoyaLog.subsystem, category: "Audio")

/// The Core Audio calls the reservation needs, behind a seam so the rules in
/// `InputReservation` can be driven by a fake. `SystemHogMode` is the real one.
@MainActor
protocol HogModeControl {
    /// The receiver's input device, if Core Audio publishes one right now.
    func receiverInput() -> AudioObjectID?
    /// The pid holding `device` exclusively, or `HogMode.nobody`.
    func owner(of device: AudioObjectID) throws(HALError) -> pid_t
    /// Hog mode is a toggle: the value written is ignored. It takes a free
    /// device, releases one this process holds, and leaves one held by another
    /// process alone. Returns the owner afterwards.
    func toggle(_ device: AudioObjectID) throws(HALError) -> pid_t
    /// Whether some process is capturing from `device` at the moment.
    func isInUse(_ device: AudioObjectID) -> Bool
}

enum HogMode {
    /// `kAudioDevicePropertyHogMode` when no process holds the device.
    static let nobody: pid_t = -1
}

struct HALError: Error, Sendable, Equatable, CustomStringConvertible {
    enum Operation: String, Sendable {
        case readOwner = "reading the hog-mode owner"
        case toggle = "toggling hog mode"
    }

    let operation: Operation
    /// `noErr` when the call succeeded and changed nothing it should have.
    let status: OSStatus

    var description: String {
        guard status != noErr else { return "\(operation.rawValue) had no effect" }
        return "\(operation.rawValue) failed with \(status.fourCharacterCode)"
    }
}

/// What the reservation is doing. Settings shows it and every change is logged.
enum ReservationStatus: Sendable, Equatable {
    /// Not wanted, so nothing is held.
    case released
    /// This process holds the receiver's input. Other processes cannot capture
    /// from it, and coreaudiod has moved their default input elsewhere.
    case holding
    /// Wanted, but another process already holds the input exclusively.
    case heldElsewhere(pid_t)
    /// Wanted, but Core Audio has no input for the receiver.
    case noInputDevice
    case failed(HALError)
}

/// Holds the receiver's Core Audio input in hog mode while it is wanted, so
/// that macOS — and every app that follows the system input — moves to another
/// microphone, the way it would if the receiver had been unplugged.
///
/// A real unplug cannot be faked from here: `usbaudiod` owns the audio
/// interfaces and refuses to give them up (see the `mic-availability` devlog).
/// Hog mode is the strongest signal left. It needs no microphone permission
/// and dies with the process, so a crash cannot leave the input blocked.
///
/// Called on every state change rather than on edges: each call compares what
/// is wanted against what Core Audio says now, which also covers the receiver
/// re-enumerating under a new device id and another app letting go.
@MainActor
@Observable
final class InputReservation {
    private(set) var status: ReservationStatus = .released

    private let hal: any HogModeControl
    private let processID: pid_t
    /// The device this process took. The only one it may ever toggle again —
    /// toggling anything else takes it rather than releasing it.
    private var held: AudioObjectID?

    init(hal: any HogModeControl = SystemHogMode(), processID: pid_t = getpid()) {
        self.hal = hal
        self.processID = processID
    }

    func update(wanted: Bool) {
        let next = wanted ? hold() : release()
        guard next != status else { return }
        status = next
        report(next)
    }

    private func hold() -> ReservationStatus {
        // Still ours: one read per poll instead of walking every device.
        if let held, (try? hal.owner(of: held)) == processID { return .holding }
        held = nil
        guard let device = hal.receiverInput() else { return .noInputDevice }
        do {
            let owner = try hal.owner(of: device)
            guard owner != processID else {
                held = device
                return .holding
            }
            guard owner == HogMode.nobody else { return .heldElsewhere(owner) }
            if hal.isInUse(device) {
                logger.notice("Taking the receiver's input while another app is capturing from it; that capture pauses until a transmitter connects")
            }
            // Read and write are two calls, so another process can take the
            // device between them. The toggle then leaves it with them, and the
            // owner it reports says so.
            let after = try hal.toggle(device)
            guard after == processID else {
                return after == HogMode.nobody ? .failed(HALError(operation: .toggle, status: noErr)) : .heldElsewhere(after)
            }
            held = device
            return .holding
        } catch {
            return .failed(error)
        }
    }

    private func release() -> ReservationStatus {
        guard let device = held else { return .released }
        let owner: pid_t
        do {
            owner = try hal.owner(of: device)
        } catch {
            // A device that no longer answers has gone — the receiver was
            // unplugged or re-enumerated — and the hold went with it.
            logger.info("The held input no longer answers (\(error.description, privacy: .public)); nothing left to release")
            held = nil
            return .released
        }
        guard owner == processID else {
            held = nil
            return .released
        }
        do {
            let after = try hal.toggle(device)
            guard after != processID else { return .failed(HALError(operation: .toggle, status: noErr)) }
        } catch {
            // `held` stays set, so the next update tries again.
            return .failed(error)
        }
        held = nil
        return .released
    }

    private func report(_ status: ReservationStatus) {
        switch status {
        case .released:
            logger.notice("Receiver input released")
        case .holding:
            logger.notice("Receiver input reserved: no transmitter is on")
        case .heldElsewhere(let pid):
            logger.notice("Receiver input is held by \(Self.name(of: pid), privacy: .public); not reserving it")
        case .noInputDevice:
            logger.error("No Core Audio input matches the receiver; nothing to reserve")
        case .failed(let error):
            logger.error("Receiver input reservation: \(error.description, privacy: .public)")
        }
    }

    /// The app behind a pid, for the log and for Settings. Processes without
    /// an app bundle have no name, so the pid is always there.
    static func name(of pid: pid_t) -> String {
        guard let name = NSRunningApplication(processIdentifier: pid)?.localizedName else { return "pid \(pid)" }
        return "\(name) (pid \(pid))"
    }
}

extension OSStatus {
    /// Core Audio statuses are mostly four-character codes ('!obj', 'nope').
    var fourCharacterCode: String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: self).bigEndian, Array.init)
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }), let code = String(bytes: bytes, encoding: .ascii) else {
            return "\(self)"
        }
        return "'\(code)' (\(self))"
    }
}
