@testable import BoyaManager
import CoreAudio
import Testing

/// The rules for holding the receiver's input, against a Core Audio that
/// enforces hog mode's toggle semantics. Hog mode is a toggle, so the bugs that
/// matter all look like one write too many or one to the wrong device — and
/// each of them hands a microphone to the wrong process.
@Suite("Input reservation")
@MainActor
struct InputReservationTests {
    private let receiver = FakeHogMode.receiverID

    private func make() -> (InputReservation, FakeHogMode) {
        let hal = FakeHogMode()
        return (InputReservation(hal: hal, processID: FakeHogMode.ourPID), hal)
    }

    @Test("A free receiver input is taken when wanted")
    func takesAFreeInput() {
        let (reservation, hal) = make()

        reservation.update(wanted: true)

        #expect(reservation.status == .holding)
        #expect(hal.owners[receiver] == FakeHogMode.ourPID)
        #expect(hal.toggles == 1)
    }

    @Test("Asking again while holding never toggles the input back to everyone")
    func repeatedUpdatesDoNotToggleBack() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)

        for _ in 0..<5 { reservation.update(wanted: true) }

        #expect(hal.owners[receiver] == FakeHogMode.ourPID, "a second toggle hands the input back to every app")
        #expect(hal.toggles == 1)
        #expect(reservation.status == .holding)
    }

    @Test("The input is handed back when no longer wanted")
    func releasesWhenUnwanted() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)

        reservation.update(wanted: false)

        #expect(reservation.status == .released)
        #expect(hal.owners[receiver] == HogMode.nobody)
        #expect(hal.toggles == 2)
    }

    @Test("Releasing again does not toggle the input back to this process")
    func repeatedReleaseIsInert() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)
        reservation.update(wanted: false)

        for _ in 0..<5 { reservation.update(wanted: false) }

        #expect(hal.owners[receiver] == HogMode.nobody, "a toggle on a free device takes it")
        #expect(hal.toggles == 2)
    }

    @Test("Nothing in Core Audio is touched while nothing is wanted or held")
    func unwantedTouchesNothing() {
        let (reservation, hal) = make()

        for _ in 0..<3 { reservation.update(wanted: false) }

        #expect(hal.reads == 0)
        #expect(hal.toggles == 0)
        #expect(reservation.status == .released)
    }

    @Test("An input another app holds is neither taken nor released")
    func leavesAnotherAppsHoldAlone() {
        let (reservation, hal) = make()
        hal.owners[receiver] = FakeHogMode.otherPID

        reservation.update(wanted: true)
        let whileWanted = reservation.status
        reservation.update(wanted: false)

        #expect(whileWanted == .heldElsewhere(FakeHogMode.otherPID))
        #expect(reservation.status == .released)
        #expect(hal.owners[receiver] == FakeHogMode.otherPID)
        #expect(hal.toggles == 0, "nothing this process does may touch another process's hold")
    }

    @Test("The input is taken once the other app lets go")
    func takesItOnceFreed() {
        let (reservation, hal) = make()
        hal.owners[receiver] = FakeHogMode.otherPID
        reservation.update(wanted: true)

        hal.owners[receiver] = HogMode.nobody
        reservation.update(wanted: true)

        #expect(reservation.status == .holding)
        #expect(hal.owners[receiver] == FakeHogMode.ourPID)
    }

    @Test("Another app taking the input between the look and the toggle keeps it")
    func lostRaceIsReportedNotReversed() {
        let (reservation, hal) = make()
        hal.stealBeforeNextToggle = FakeHogMode.otherPID

        reservation.update(wanted: true)
        let afterRace = reservation.status
        reservation.update(wanted: false)

        #expect(afterRace == .heldElsewhere(FakeHogMode.otherPID))
        #expect(hal.owners[receiver] == FakeHogMode.otherPID)
        #expect(hal.toggles == 1, "the release must not toggle a device this process never got")
    }

    @Test("A release after the receiver re-enumerated does not take the new device")
    func releaseAfterReenumerationDoesNotTakeTheNewDevice() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)
        // The old device and its hold vanish; a new, free one appears.
        hal.owners = [130: HogMode.nobody]
        hal.receiver = 130

        reservation.update(wanted: false)

        #expect(hal.owners[130] == HogMode.nobody, "toggling the new device would take it, not release it")
        #expect(hal.toggles == 1)
        #expect(reservation.status == .released)
    }

    @Test("A receiver that re-enumerates while wanted is taken again under its new id")
    func reenumeratedInputIsTakenAgain() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)
        hal.owners = [130: HogMode.nobody]
        hal.receiver = 130

        reservation.update(wanted: true)

        #expect(reservation.status == .holding)
        #expect(hal.owners[130] == FakeHogMode.ourPID)
    }

    @Test("With no receiver input the status says so, and the input is taken once it appears")
    func waitsForTheInputToAppear() {
        let (reservation, hal) = make()
        hal.receiver = nil

        reservation.update(wanted: true)
        let beforeAppearing = reservation.status
        hal.receiver = receiver
        reservation.update(wanted: true)

        #expect(beforeAppearing == .noInputDevice)
        #expect(reservation.status == .holding)
        #expect(hal.toggles == 1)
    }

    @Test("A release Core Audio refuses is tried again on the next update")
    func failedReleaseIsRetried() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)
        hal.failNextToggle = kAudioHardwareUnspecifiedError

        reservation.update(wanted: false)
        let afterRefusal = reservation.status
        let ownerAfterRefusal = hal.owners[receiver]
        reservation.update(wanted: false)

        #expect(afterRefusal == .failed(HALError(operation: .toggle, status: kAudioHardwareUnspecifiedError)))
        #expect(ownerAfterRefusal == FakeHogMode.ourPID)
        #expect(reservation.status == .released)
        #expect(hal.owners[receiver] == HogMode.nobody, "a refused release left the input blocked for good")
    }

    @Test("A take Core Audio refuses is reported and tried again")
    func failedTakeIsRetried() {
        let (reservation, hal) = make()
        hal.failNextToggle = kAudioHardwareIllegalOperationError

        reservation.update(wanted: true)
        let afterRefusal = reservation.status
        reservation.update(wanted: true)

        #expect(afterRefusal == .failed(HALError(operation: .toggle, status: kAudioHardwareIllegalOperationError)))
        #expect(reservation.status == .holding)
        #expect(hal.owners[receiver] == FakeHogMode.ourPID)
    }

    @Test("Unplugging the receiver while held leaves nothing to release")
    func unplugWhileHeld() {
        let (reservation, hal) = make()
        reservation.update(wanted: true)
        hal.owners = [:]

        reservation.update(wanted: false)

        #expect(reservation.status == .released)
        #expect(hal.toggles == 1)
    }

    @Test("An input another app is capturing from is still taken")
    func takesAnInputInUse() {
        let (reservation, hal) = make()
        hal.inUse = true

        reservation.update(wanted: true)

        #expect(reservation.status == .holding)
        #expect(hal.owners[receiver] == FakeHogMode.ourPID)
    }
}
