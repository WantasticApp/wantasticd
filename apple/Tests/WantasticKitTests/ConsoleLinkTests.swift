import Foundation
import Testing
@testable import WantasticKit

/// The app-session marker (ISPApp-TunnelHub docs/app-sessions.md).
@Suite struct ConsoleLinkTests {
    @Test func addsTheMarkerAndKeepsTheQuery() {
        let url = URL(string: "https://console.wantastic.app/login?next=%2Fdevices")!
        #expect(ConsoleLink.marked(url, client: "app-ios").absoluteString
            == "https://console.wantastic.app/login?next=%2Fdevices&client=app-ios")
    }

    @Test func putsTheMarkerBeforeTheFragment() {
        let link = "https://console.wantastic.app/#desktop?claim_public_key=ab%2Bc&hostname=iPhone"
        #expect(ConsoleLink.marked(link, client: "app-ios")
            == "https://console.wantastic.app/?client=app-ios#desktop?claim_public_key=ab%2Bc&hostname=iPhone")
    }

    @Test func isIdempotentAndReplacesAnotherValue() {
        let once = ConsoleLink.marked("https://console.wantastic.app/dashboard", client: "app-mac")
        #expect(once == "https://console.wantastic.app/dashboard?client=app-mac")
        #expect(ConsoleLink.marked(once, client: "app-mac") == once)
        #expect(ConsoleLink.marked("https://console.wantastic.app/dashboard?client=web&a=1", client: "app-ios")
            == "https://console.wantastic.app/dashboard?a=1&client=app-ios")
    }

    @Test func leavesOtherHostsAlone() {
        let policy = "https://wantastic.app/privacy"
        #expect(ConsoleLink.marked(policy, client: "app-ios") == policy)
        #expect(ConsoleLink.marked("https://staging.example/devices", client: "app-ios", extraHosts: ["staging.example"])
            == "https://staging.example/devices?client=app-ios")
        #expect(ConsoleLink.marked("https://hub.example/#desktop?k=1", client: "app-mac", force: true)
            == "https://hub.example/?client=app-mac#desktop?k=1")
    }

    @Test func thePlatformValuesMatchTheContract() {
        #if os(iOS)
        #expect(AppIdentity.consoleClient == "app-ios")
        #else
        #expect(AppIdentity.consoleClient == "app-mac")
        #expect(AppIdentity.appGroup == "group.app.wantastic.mac")
        #expect(AppIdentity.keychainService == "app.wantastic.mac.console")
        #endif
    }
}
