import Testing
@testable import WantasticTray

@Suite struct FirewallStealthTests {
    @Test func thePreferencesFileDecides() {
        #expect(FirewallStealth.isOn(preferences: ["globalstate": 1, "stealthenabled": 1]) == true)
        #expect(FirewallStealth.isOn(preferences: ["globalstate": 2, "stealthenabled": 1]) == true)
        #expect(FirewallStealth.isOn(preferences: ["globalstate": 0, "stealthenabled": 1]) == false)
        #expect(FirewallStealth.isOn(preferences: ["globalstate": 1, "stealthenabled": 0]) == false)
        #expect(FirewallStealth.isOn(preferences: ["globalstate": 1]) == false)
    }

    /// macOS 15 and later have no preferences file. Nothing else is a
    /// reliable signal (the blackhole sysctls can be set without stealth
    /// mode), so the answer is unknown and the notice stays hidden.
    @Test func withoutThePreferencesFileNothingIsShown() {
        #expect(FirewallStealth.isOn(preferences: nil) == nil)
        #expect(FirewallStealth.isOn(preferences: [:]) == nil)
        #expect(FirewallStealth.isOn(preferences: ["stealthenabled": 1]) == nil)
    }

    @Test func theLiveReadMatchesThePreferencesFile() {
        let live = FirewallStealth.isOn()
        if FirewallStealth.readPreferences() == nil {
            #expect(live == nil)
        }
    }
}
