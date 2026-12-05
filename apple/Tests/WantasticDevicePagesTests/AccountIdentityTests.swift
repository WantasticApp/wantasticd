import Foundation
import Testing
import WantasticKit
@testable import WantasticDevicePages

// The owner's report: the OLT (10.255.255.50) and this Mac (10.255.255.52)
// share an account, yet Ping "from this Mac" said "another account
// (tenant-e2322aa9)" and disabled Start. The core lists peer keys in hex and
// only the peers it has punched; the console lists every device in base64.

private let oltBase64 = "q83vEjRWeJC6ze8SNFZ4kLrN7xI0VniQus3vEjRWeJA="
private let oltHex = "abcdef1234567890bacdef1234567890bacdef1234567890bacdef1234567890"

@Test func wireGuardKeySpellings() {
    #expect(WireGuardKey.canonical(oltHex) == oltBase64)
    #expect(WireGuardKey.canonical(oltBase64) == oltBase64)
    #expect(WireGuardKey.same(oltHex, oltBase64))
    #expect(WireGuardKey.same(oltHex.uppercased(), oltBase64))
    #expect(!WireGuardKey.same("", ""))
    #expect(!WireGuardKey.same(oltBase64, "AAAA"))
}

@Test func hexTunnelPeerMatchesBase64ConsoleDevice() {
    let m = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "10.255.255.50", tunnelPeerKeys: [oltHex],
                                  thisMacInConsoleAccount: false, vpnTenant: nil, consoleTenantID: nil,
                                  thisMacAddresses: [])
    #expect(m == .same)
}

@Test func consoleListingThisMacProvesSameAccount() {
    // The OLT is not among the core's punched peers.
    let m = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "10.255.255.50", tunnelPeerKeys: ["hub"],
                                  thisMacInConsoleAccount: true, vpnTenant: "Account 1",
                                  consoleTenantID: "e2322aa9-0000-4000-8000-000000000000", thisMacAddresses: [])
    #expect(m == .same)
}

@Test func tenantIDsDecide() {
    let same = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "", tunnelPeerKeys: [],
                                     thisMacInConsoleAccount: false, vpnTenant: "tenant-e2322aa9",
                                     consoleTenantID: "E2322AA9-1111-4000-8000-000000000000", thisMacAddresses: [])
    #expect(same == .same)
    let other = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "10.255.255.50", tunnelPeerKeys: [],
                                      thisMacInConsoleAccount: false, vpnTenant: "tenant-e2322aa9",
                                      consoleTenantID: "77aa1100-1111-4000-8000-000000000000",
                                      thisMacAddresses: ["10.255.255.52/24"])
    // A mismatch is not proof (the core's "tenant-…" name is unverified):
    // the overlay subnet decides, and without it the match is unknown.
    #expect(other == .same)
    let unsure = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "100.64.0.9", tunnelPeerKeys: [],
                                       thisMacInConsoleAccount: false, vpnTenant: "tenant-e2322aa9",
                                       consoleTenantID: "77aa1100-1111-4000-8000-000000000000",
                                       thisMacAddresses: ["10.255.255.52/24"])
    #expect(unsure == .unknown)
}

@Test func overlaySubnetFallback() {
    let m = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "10.255.255.50/32", tunnelPeerKeys: [],
                                  thisMacInConsoleAccount: false, vpnTenant: "Account 1", consoleTenantID: nil,
                                  thisMacAddresses: ["10.255.255.52/32"])
    #expect(m == .same)
    #expect(AccountIdentity.inOverlaySubnet("10.255.255.50", of: ["10.255.255.52/24"]))
    #expect(!AccountIdentity.inOverlaySubnet("10.255.254.50", of: ["10.255.255.52/24"]))
    #expect(AccountIdentity.inOverlaySubnet("10.255.254.50", of: ["10.255.255.52/16"]))
    #expect(!AccountIdentity.inOverlaySubnet("10.255.255.52", of: ["10.255.255.52/24"]))
}

@Test func unprovenIsUnknownAndNeverBlocks() {
    let m = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "100.64.0.9", tunnelPeerKeys: [],
                                  thisMacInConsoleAccount: false, vpnTenant: "Account 1", consoleTenantID: nil,
                                  thisMacAddresses: ["10.255.255.52/24"])
    #expect(m == .unknown)
    let access = DirectAccess.evaluate(tunnelUp: true, account: m, deviceOnline: true, deviceName: "OLT",
                                       hasAddress: true, vpnAccountName: "Example")
    #expect(access == .ok)
    let d = DeviceStrings("en")
    #expect(d.reason(access) == nil)
    #expect(d.warning(access, account: m)?.contains("Couldn't confirm") == true)
    #expect(d.warning(access, account: .same) == nil)
}

@Test func ownersOLTCaseIsReachable() {
    // Exactly the screenshot: the core's peers are the hub and two punched
    // peers in hex, the console account holds this Mac, the core's account
    // is still "Account 1".
    let m = AccountIdentity.match(devicePublicKey: oltBase64, deviceAddress: "10.255.255.50",
                                  tunnelPeerKeys: [String(repeating: "0", count: 64), String(repeating: "1", count: 64)],
                                  thisMacInConsoleAccount: true, vpnTenant: "Account 1",
                                  consoleTenantID: "e2322aa9-aaaa-4000-8000-000000000000",
                                  thisMacAddresses: ["10.255.255.52/24"])
    #expect(DirectAccess.evaluate(tunnelUp: true, account: m, deviceOnline: true, deviceName: "OLT", hasAddress: true,
                                  vpnAccountName: "Example") == .ok)
}

@Test func generatedTenantNamesAreRecognised() {
    #expect(AccountIdentity.overlayTenantPrefix("tenant-e2322aa9") == "e2322aa9")
    #expect(AccountIdentity.isGeneratedName("tenant-e2322aa9"))
    #expect(!AccountIdentity.isGeneratedName("Tenant Networks"))
    #expect(!AccountIdentity.isGeneratedName("Account 1"))
}

@Test func byteTextIsOneFormat() {
    let en = Locale(identifier: "en")
    #expect(ByteText.string(Int64(0), locale: en) == "0 B")
    #expect(ByteText.string(Int64(5_300_000), locale: en) == "5.3 MB")
    #expect(ByteText.string(UInt64(3_730_000_000), locale: en) == "3.73 GB")
    #expect(ByteText.string(Int64(5_300_000), locale: Locale(identifier: "fr")).hasPrefix("5,3"))
}
