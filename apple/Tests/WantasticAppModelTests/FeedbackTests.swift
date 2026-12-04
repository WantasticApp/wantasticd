import Testing
@testable import WantasticAppModel
import WantasticControl
import WantasticTray

/// Which haptic the iOS app plays for which result (Feedback.swift).
@Suite struct FeedbackTests {
    @Test func connectAndDisconnectSucceed() {
        #expect(Haptics.hero(from: .disconnected, to: .connected) == .success)
        #expect(Haptics.hero(from: .connected, to: .disconnected) == .success)
        #expect(Haptics.hero(from: .exitActive, to: .disconnected) == .success)
        #expect(Haptics.hero(from: .noInternet, to: .disconnected) == .success)
        // Not a new connection: no success buzz.
        #expect(Haptics.hero(from: .exitActive, to: .connected) == nil)
        #expect(Haptics.hero(from: .noInternet, to: .connected) == nil)
        // The exit node's own haptic comes from the choice, not the hero.
        #expect(Haptics.hero(from: .connected, to: .exitActive) == nil)
        #expect(Haptics.hero(from: .connected, to: .noInternet) == .warning)
        #expect(Haptics.hero(from: .connected, to: .connected) == nil)
        #expect(Haptics.hero(from: .disconnected, to: .notSignedIn) == nil)
    }

    /// Launch (no status yet) and failed reads are not user actions.
    @Test func noBuzzOnLaunchOrFailedRead() {
        #expect(Haptics.hero(from: .daemonDown, to: .connected) == nil)
        #expect(Haptics.hero(from: .daemonDown, to: .exitActive) == nil)
        #expect(Haptics.hero(from: .daemonDown, to: .disconnected) == nil)
        #expect(Haptics.hero(from: .connected, to: .daemonDown) == nil)
        #expect(Haptics.hero(from: .disconnected, to: .daemonDown) == nil)
    }

    private func result(sent: Int, received: Int) -> PingResult {
        PingResult(sent: sent, received: received)
    }

    @Test func pingAllSucceedsWarnsOrFails() {
        #expect(Haptics.pingAll(PingResponse(results: [result(sent: 3, received: 3), result(sent: 3, received: 1)])) == .success)
        #expect(Haptics.pingAll(PingResponse(results: [result(sent: 3, received: 3), result(sent: 3, received: 0)])) == .warning)
        #expect(Haptics.pingAll(PingResponse(results: [result(sent: 3, received: 0)])) == .error)
        // Nothing to ping is not a failure.
        #expect(Haptics.pingAll(PingResponse(results: [])) == .success)
        #expect(Haptics.pingAll(PingResponse(results: [result(sent: 0, received: 0)])) == .success)
        #expect(Haptics.pingAll(PingResponse(error: "tunnel not running")) == .error)
        #expect(Haptics.pingAll(nil) == .error)
    }

    @Test func togglesSelectOnlyWhenApplied() {
        #expect(Haptics.toggle(requested: true, now: true, failed: false) == .selection)
        #expect(Haptics.toggle(requested: false, now: false, failed: false) == .selection)
        #expect(Haptics.toggle(requested: true, now: false, failed: false) == .error)
        #expect(Haptics.toggle(requested: true, now: nil, failed: false) == .error)
        #expect(Haptics.toggle(requested: true, now: true, failed: true) == .error)
    }

    @Test func pulsesRepeatTheSameHaptic() {
        let first = HapticPulse().next(.selection)
        let second = first.next(.selection)
        #expect(first != second)
        #expect(second.haptic == .selection)
    }
}
