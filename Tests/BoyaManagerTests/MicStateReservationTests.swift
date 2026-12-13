@testable import BoyaManager
import Foundation
import Testing

/// When the receiver's input is held away from other apps, decided from what
/// the session reports. Core Audio is the fake that enforces hog mode's toggle
/// rules, so "held" below means the fake input really ended up with us.
@Suite("Mic state, input reservation")
@MainActor
struct MicStateReservationTests {
    private let receiver = FakeHogMode.receiverID

    private func makeState(reserving: Bool = true) -> (MicState, FakeHogMode) {
        let preferences = Preferences(defaults: scratchUserDefaults())
        preferences.reserveInputWhileOffline = reserving
        let hal = FakeHogMode()
        let state = MicState(
            preferences: preferences,
            notifications: FakeNotificationCentre(permission: .allowed),
            reservation: InputReservation(hal: hal, processID: FakeHogMode.ourPID)
        )
        return (state, hal)
    }

    /// The captured dump with the two online flags set as given; nil leaves
    /// the flag out, the way a reply with a missing attribute would.
    private func snapshot(tx1: UInt8?, tx2: UInt8?) -> AttributeSnapshot {
        var values = Fixtures.getAllExpected
        values[Attr.tx1Online.rawValue] = tx1.map { [$0] }
        values[Attr.tx2Online.rawValue] = tx2.map { [$0] }
        return AttributeSnapshot(status: 0, values: values)
    }

    /// Runs `check` every 10 ms until it holds or the deadline passes.
    private func settle(within timeout: Duration = .seconds(10), until check: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return check()
    }

    private struct WantedCase {
        let label: String
        let reserving: Bool
        let ready: Bool
        let tx1: UInt8?
        let tx2: UInt8?
        let wanted: Bool
    }

    @Test("The input is wanted only when connected, reporting, and both transmitters are off")
    func wantedOnlyWhenCertain() {
        let cases = [
            WantedCase(label: "both off", reserving: true, ready: true, tx1: 0, tx2: 0, wanted: true),
            WantedCase(label: "TX1 on", reserving: true, ready: true, tx1: 1, tx2: 0, wanted: false),
            WantedCase(label: "TX2 on", reserving: true, ready: true, tx1: 0, tx2: 1, wanted: false),
            WantedCase(label: "both on", reserving: true, ready: true, tx1: 1, tx2: 1, wanted: false),
            WantedCase(label: "TX1 flag missing", reserving: true, ready: true, tx1: nil, tx2: 0, wanted: false),
            WantedCase(label: "TX2 flag missing", reserving: true, ready: true, tx1: 0, tx2: nil, wanted: false),
            WantedCase(label: "receiver not connected", reserving: true, ready: false, tx1: 0, tx2: 0, wanted: false),
            WantedCase(label: "setting off", reserving: false, ready: true, tx1: 0, tx2: 0, wanted: false),
        ]

        for entry in cases {
            let (state, _) = makeState(reserving: entry.reserving)
            if entry.ready { state.apply(.state(.ready)) }
            state.apply(.snapshot(snapshot(tx1: entry.tx1, tx2: entry.tx2)))

            #expect(state.wantsInputReserved == entry.wanted, "\(entry.label)")
        }
    }

    @Test("Connected but not yet polled is not 'both off'")
    func noReportIsNotOffline() {
        let (state, hal) = makeState()

        state.apply(.state(.ready))

        #expect(!state.wantsInputReserved)
        #expect(hal.owners[receiver] == HogMode.nobody)
    }

    @Test("The reservation follows the transmitters poll by poll")
    func followsTheTransmitters() {
        let (state, hal) = makeState()
        state.apply(.state(.ready))
        var owners: [pid_t?] = []

        for (tx1, tx2) in [(0, 1), (0, 0), (1, 0), (0, 0), (0, 0)] as [(UInt8, UInt8)] {
            state.apply(.snapshot(snapshot(tx1: tx1, tx2: tx2)))
            owners.append(hal.owners[receiver])
        }

        let us = FakeHogMode.ourPID
        let nobody = HogMode.nobody
        #expect(owners == [nobody, us, nobody, us, us])
        #expect(hal.toggles == 3, "the repeated 'both off' poll must not toggle the input back")
        #expect(state.inputReservation == .holding)
    }

    @Test("Losing the receiver lets go of its input")
    func receiverLossReleases() {
        let (state, hal) = makeState()
        state.apply(.state(.ready))
        state.apply(.snapshot(snapshot(tx1: 0, tx2: 0)))

        state.apply(.state(.waitingToRetry(reason: .transport, attempt: 1, seconds: 1)))

        #expect(state.inputReservation == .released)
        #expect(hal.owners[receiver] == HogMode.nobody)
    }

    @Test("The setting acts the moment it is switched, without waiting for a poll")
    func settingActsImmediately() {
        let (state, hal) = makeState(reserving: false)
        state.apply(.state(.ready))
        state.apply(.snapshot(snapshot(tx1: 0, tx2: 0)))

        state.reservesInputWhileOffline = true
        let ownerWhenOn = hal.owners[receiver]
        state.reservesInputWhileOffline = false

        #expect(ownerWhenOn == FakeHogMode.ourPID)
        #expect(hal.owners[receiver] == HogMode.nobody)
        #expect(state.inputReservation == .released)
    }

    @Test("Stopping the app lets go of the input")
    func stopReleases() {
        let (state, hal) = makeState()
        state.apply(.state(.ready))
        state.apply(.snapshot(snapshot(tx1: 0, tx2: 0)))

        state.stop()

        #expect(hal.owners[receiver] == HogMode.nobody)
        #expect(state.inputReservation == .released)
    }

    @Test("With the setting off, Core Audio is never touched")
    func settingOffTouchesNothing() {
        let (state, hal) = makeState(reserving: false)

        state.apply(.state(.ready))
        state.apply(.snapshot(snapshot(tx1: 0, tx2: 0)))
        state.apply(.snapshot(snapshot(tx1: 1, tx2: 0)))
        state.apply(.state(.idle))
        state.stop()

        #expect(hal.reads == 0)
        #expect(hal.toggles == 0)
    }

    @Test("Over the real session, a transmitter going off and on takes and releases the input")
    func followsTheReceiverEndToEnd() async {
        let accessory = FakeAccessory()
        let (deviceEvents, deviceContinuation) = AsyncStream.makeStream(of: DeviceEvent.self)
        let session = ReceiverSession(
            makeLink: { IAP2Link(transport: accessory, initialSequence: 0x40) },
            deviceEvents: deviceEvents,
            sleeper: Clock().sleeper()
        )
        let (state, hal) = makeState()
        state.attach(to: session)
        let running = Task { await session.run() }
        deviceContinuation.yield(.arrived)

        // The captured dump has TX2 on, so nothing is held to begin with.
        let connected = await settle { state.connection.isReady && state.transmitters[1].isOnline }
        let ownerWhileOn = hal.owners[receiver]

        await accessory.report(.tx2Online, as: 0)
        let heldWhenOff = await settle { state.inputReservation == .holding }
        let ownerWhenOff = hal.owners[receiver]

        await accessory.report(.tx2Online, as: 1)
        let releasedWhenBack = await settle { state.inputReservation == .released }
        let ownerWhenBack = hal.owners[receiver]

        await accessory.report(.tx2Online, as: 0)
        let heldAgain = await settle { state.inputReservation == .holding }
        // Pulled out: the session loses the link, and Core Audio loses the
        // device and the hold with it.
        await accessory.unplug()
        hal.owners[receiver] = nil
        let releasedOnUnplug = await settle { !state.connection.isReady && state.inputReservation == .released }

        #expect(connected, "the session never reported TX2 on")
        #expect(ownerWhileOn == HogMode.nobody)
        #expect(heldWhenOff, "the input was not taken after TX2 went off")
        #expect(ownerWhenOff == FakeHogMode.ourPID)
        #expect(releasedWhenBack, "the input was not handed back when TX2 came back")
        #expect(ownerWhenBack == HogMode.nobody)
        #expect(heldAgain)
        #expect(releasedOnUnplug, "losing the receiver left the reservation in place")

        // Awaited, not deferred into a detached task: a session torn down that
        // way outlives its test and keeps running alongside the next one.
        state.stop()
        await session.shutdown()
        deviceContinuation.finish()
        running.cancel()
        await running.value
    }
}
