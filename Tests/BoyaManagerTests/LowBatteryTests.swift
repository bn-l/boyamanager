@testable import BoyaManager
import Foundation
import Testing

/// Outside the suite, which is `@MainActor`: the recorder runs this off it.
private func sawSnapshot(_ events: [SessionEvent]) -> Bool {
    events.contains { if case .snapshot = $0 { true } else { false } }
}

/// The popover that opens by itself on a low battery, and the half-second
/// polling that runs while a transmitter is on its last bar.
@Suite("Low battery")
@MainActor
struct LowBatteryTests {
    private func makeState(
        notifications: Bool = true,
        notifyLowBattery: Bool = true,
        opensPopover: Bool = true,
        centre: FakeNotificationCentre = FakeNotificationCentre(permission: .allowed)
    ) async -> MicState {
        let preferences = Preferences(defaults: scratchUserDefaults())
        preferences.notificationsEnabled = notifications
        preferences.notifyLowBattery = notifyLowBattery
        preferences.openPopoverOnLowBattery = opensPopover
        let state = MicState(preferences: preferences, notifications: centre)
        await state.refreshNotificationPermission()
        return state
    }

    /// The captured `get_all`, with attributes overridden for the case at hand.
    /// As captured, TX1 is docked with a stale battery of 0 and TX2 is on at 3.
    private func snapshot(_ overrides: [Attr: UInt8] = [:]) -> AttributeSnapshot {
        var values = Fixtures.getAllExpected
        for (attr, value) in overrides { values[attr.rawValue] = [value] }
        return AttributeSnapshot(status: 0, values: values)
    }

    private func settle(within timeout: Duration = .seconds(10), until check: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return check()
    }

    // MARK: - opening the popover

    @Test("Reaching the last bar opens the popover once per online period, not once per poll")
    func opensOncePerOnlinePeriod() async {
        let state = await makeState()
        var opened = 0
        state.onLowBattery = { opened += 1 }
        state.apply(.state(.ready))

        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 3])))
        let whileHealthy = opened
        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 1])))
        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 1])))
        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 0])))
        let afterRunningDown = opened
        state.apply(.snapshot(snapshot([.tx2Online: 0, .tx2Battery: 0])))
        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 1])))

        #expect(whileHealthy == 0)
        #expect(afterRunningDown == 1, "one bar, one bar again, then none is one low battery, not \(afterRunningDown)")
        #expect(opened == 2, "coming back on still low is a new online period and opens it again")
    }

    @Test("The popover opens for a low battery whatever the notification settings and permission say")
    func opensWithoutNotifications() async {
        let state = await makeState(
            notifications: false,
            notifyLowBattery: false,
            centre: FakeNotificationCentre(permission: .denied)
        )
        var opened = 0
        state.onLowBattery = { opened += 1 }
        state.apply(.state(.ready))

        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 1])))

        #expect(opened == 1)
        #expect(state.notificationLog.isEmpty, "notifications are off, yet \(state.notificationLog) were posted")
    }

    @Test("With the setting off the popover stays shut, and the notification still goes out")
    func settingOffLeavesItShut() async {
        let state = await makeState(opensPopover: false)
        var opened = 0
        state.onLowBattery = { opened += 1 }
        state.apply(.state(.ready))

        state.apply(.snapshot(snapshot([.tx2Online: 1, .tx2Battery: 1])))

        #expect(opened == 0)
        #expect(state.notificationLog.count { $0.contains("battery low") } == 1, "the two settings are independent")
    }

    /// A docked transmitter keeps its last reading. The captured dump already
    /// has TX1 docked at a stale 0, which is exactly the case.
    @Test("A docked transmitter's stale last bar opens nothing, warns of nothing, and leaves polling alone")
    func staleBatteryIsIgnored() async {
        let state = await makeState()
        var opened = 0
        state.onLowBattery = { opened += 1 }
        state.apply(.state(.ready))

        state.apply(.snapshot(snapshot()))
        state.apply(.snapshot(snapshot([.tx2Online: 0, .tx2Battery: 1])))

        #expect(opened == 0)
        #expect(state.lowBatteryTransmitters.isEmpty)
        #expect(!state.isSwapLikely)
    }

    @Test("The warning names exactly the transmitters that are on and on their last bar")
    func warningListsTheLowOnes() async {
        let state = await makeState()
        state.apply(.state(.ready))

        state.apply(.snapshot(snapshot([.tx1Online: 1, .tx1Battery: 1, .tx2Online: 1, .tx2Battery: 2])))
        let oneLow = state.lowBatteryTransmitters.map(\.index)
        let swapLikelyWithOneLow = state.isSwapLikely
        state.apply(.snapshot(snapshot([.tx1Online: 1, .tx1Battery: 1, .tx2Online: 1, .tx2Battery: 0])))
        let bothLow = state.lowBatteryTransmitters.map(\.index)
        state.apply(.snapshot(snapshot([.tx1Online: 1, .tx1Battery: 2, .tx2Online: 1, .tx2Battery: 3])))
        let noneLow = state.lowBatteryTransmitters.map(\.index)
        let swapLikelyWithNoneLow = state.isSwapLikely
        state.apply(.snapshot(snapshot([.tx1Online: 1, .tx1Battery: 1])))
        state.apply(.state(.idle))
        let afterReceiverGone = state.lowBatteryTransmitters.map(\.index)

        #expect(oneLow == [1], "two bars is not low")
        #expect(swapLikelyWithOneLow)
        #expect(bothLow == [1, 2], "none left is low too")
        #expect(noneLow.isEmpty)
        #expect(!swapLikelyWithNoneLow, "two healthy transmitters on at once is not a swap")
        #expect(afterReceiverGone.isEmpty, "nothing from a receiver that has gone is live")
    }

    // MARK: - polling cadence

    private static let slowPolling = ReceiverSession.Timings(deviceDebounce: .milliseconds(50), idlePoll: .seconds(10))

    /// Counted rather than read off the clock, for the reason
    /// `SessionPollingTests` gives: the loop waits in slices. Five seconds of
    /// session time is half a second here; a one-second cadence fits five
    /// polls into it, a half-second one ten.
    @Test("A transmitter on its last bar polls every half second, and the slow cadence returns after")
    func swapPollsEveryHalfSecond() async throws {
        let accessory = FakeAccessory()
        let harness = await SessionHarness(
            makeLink: { IAP2Link(transport: accessory, initialSequence: 0x40, sleeper: Clock.linkSleeper) },
            timings: Self.slowPolling
        )
        harness.send(.arrived)
        let started = await harness.recorder.wait(until: sawSnapshot)

        await harness.session.setSwapLikely(true)
        let swapStart = await harness.recorder.snapshots.count
        try await Task.sleep(for: .milliseconds(500))
        let swapping = await harness.recorder.snapshots.count - swapStart

        await harness.session.setSwapLikely(false)
        try await Task.sleep(for: .milliseconds(100))
        let afterStart = await harness.recorder.snapshots.count
        try await Task.sleep(for: .milliseconds(500))
        let after = await harness.recorder.snapshots.count - afterStart
        await harness.finish()

        #expect(started, "the session never polled")
        #expect(swapping >= 7, "a transmitter is on its last bar, but the loop polled \(swapping) times in five seconds")
        #expect(after <= 1, "the swap was over, but the loop still polled \(after) times in five seconds")
    }

    @Test("A display that is asleep pauses polling even with a transmitter on its last bar")
    func sleepWinsOverSwap() async throws {
        let accessory = FakeAccessory()
        let harness = await SessionHarness(
            makeLink: { IAP2Link(transport: accessory, initialSequence: 0x40, sleeper: Clock.linkSleeper) },
            timings: Self.slowPolling
        )
        harness.send(.arrived)
        let started = await harness.recorder.wait(until: sawSnapshot)

        await harness.session.setSwapLikely(true)
        await harness.session.setDisplayAsleep(true)
        try await Task.sleep(for: .milliseconds(100))
        let start = await harness.recorder.snapshots.count
        try await Task.sleep(for: .milliseconds(500))
        let asleep = await harness.recorder.snapshots.count - start
        await harness.finish()

        #expect(started, "the session never polled")
        #expect(asleep == 0, "the display is off, but the loop polled \(asleep) times")
    }

    /// The whole chain the app runs: the receiver reports a last bar, `MicState`
    /// opens the popover and tells the session, the session speeds up, and the
    /// transmitter going off slows it down again. Polls are counted at the
    /// accessory, as `get_all` requests it received.
    @Test("Over the real session, a transmitter dropping to its last bar opens the popover and speeds polling up until it is off")
    func lowBatteryEndToEnd() async throws {
        let accessory = FakeAccessory()
        let (deviceEvents, deviceContinuation) = AsyncStream.makeStream(of: DeviceEvent.self)
        let session = ReceiverSession(
            makeLink: { IAP2Link(transport: accessory, initialSequence: 0x40, sleeper: Clock.linkSleeper) },
            deviceEvents: deviceEvents,
            timings: Self.slowPolling,
            sleeper: Clock().sleeper()
        )
        let state = await makeState()
        var opened = 0
        state.onLowBattery = { opened += 1 }
        state.attach(to: session)
        let running = Task { await session.run() }
        deviceContinuation.yield(.arrived)
        let polls: () async -> Int = {
            await accessory.hostFrames.count { $0.message == CFDMessage.getMany.rawValue }
        }

        let connected = await settle { state.connection.isReady && state.transmitters[1].isOnline }
        let idleStart = await polls()
        try await Task.sleep(for: .milliseconds(500))
        let idle = await polls() - idleStart

        await accessory.report(.tx2Battery, as: 1)
        let warned = await settle { state.lowBatteryTransmitters.map(\.index) == [2] }
        let swapStart = await polls()
        try await Task.sleep(for: .milliseconds(500))
        let swapping = await polls() - swapStart

        await accessory.report(.tx2Online, as: 0)
        let over = await settle { state.connection.isReady && !state.transmitters[1].isOnline }
        try await Task.sleep(for: .milliseconds(100))
        let afterStart = await polls()
        try await Task.sleep(for: .milliseconds(500))
        let after = await polls() - afterStart

        await session.shutdown()
        deviceContinuation.finish()
        running.cancel()
        await running.value

        #expect(connected, "the session never reported TX2 on")
        #expect(idle <= 1, "nothing is low, but the loop polled \(idle) times in five seconds")
        #expect(warned, "TX2 at one bar never showed as low")
        #expect(opened == 1, "the popover was asked to open \(opened) times")
        #expect(swapping >= 7, "TX2 is on its last bar, but the loop polled \(swapping) times in five seconds")
        #expect(over, "TX2 going off never reached the state")
        #expect(after <= 1, "TX2 is off, but the loop still polled \(after) times in five seconds")
    }
}
