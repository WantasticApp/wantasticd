import Foundation
import os
import Testing
@testable import WantasticTunnel

private let wifi = NetworkPathSnapshot(satisfied: true, interfaces: ["en0:wifi"], gateways: ["192.168.1.1:0"])
private let otherWiFi = NetworkPathSnapshot(satisfied: true, interfaces: ["en0:wifi"], gateways: ["10.0.0.1:0"])
private let ethernet = NetworkPathSnapshot(satisfied: true, interfaces: ["en7:wiredEthernet", "en0:wifi"], gateways: ["192.168.8.1:0"])
private let offline = NetworkPathSnapshot(satisfied: false)

/// `NetworkPathWatcher`: which path updates become a `network.changed`.
@Suite struct NetworkPathWatcherTests {
    /// A started watcher with a short debounce and a counter of reports.
    private func makeWatcher() async -> (FakePathSource, NetworkPathWatcher, OSAllocatedUnfairLock<Int>) {
        let source = FakePathSource()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let watcher = NetworkPathWatcher(source: source, debounce: .milliseconds(30)) { _ in
            count.withLock { $0 += 1 }
        }
        watcher.start()
        #expect(await eventually { source.isStarted })
        return (source, watcher, count)
    }

    /// Long enough for any debounce in flight to fire.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    @Test func thePathTheTunnelStartedOnIsNotReported() async throws {
        let (source, watcher, count) = await makeWatcher()
        defer { watcher.stop() }
        source.push(wifi)
        try await settle()
        #expect(count.withLock { $0 } == 0)
    }

    @Test func aBurstOfUpdatesIsReportedOnce() async throws {
        let (source, watcher, count) = await makeWatcher()
        defer { watcher.stop() }
        source.push(wifi)
        source.push(offline)
        source.push(ethernet)
        source.push(otherWiFi)
        #expect(await eventually { count.withLock { $0 } == 1 })
        try await settle()
        #expect(count.withLock { $0 } == 1)

        // A later move is a new change; the same path again is not.
        source.push(ethernet)
        #expect(await eventually { count.withLock { $0 } == 2 })
        source.push(ethernet)
        try await settle()
        #expect(count.withLock { $0 } == 2)
    }

    @Test func aBurstThatEndsWhereItStartedIsNotReported() async throws {
        let (source, watcher, count) = await makeWatcher()
        defer { watcher.stop() }
        source.push(wifi)
        source.push(offline)
        source.push(wifi)
        try await settle()
        #expect(count.withLock { $0 } == 0)
    }

    @Test func noNetworkIsNotReported() async throws {
        let (source, watcher, count) = await makeWatcher()
        defer { watcher.stop() }
        source.push(wifi)
        source.push(offline)
        try await settle()
        #expect(count.withLock { $0 } == 0)
        source.push(ethernet)
        #expect(await eventually { count.withLock { $0 } == 1 })
    }

    /// The tunnel coming up or its settings being applied re-evaluates the
    /// path: the same interfaces in another order, the IPv4/IPv6 flags
    /// flipping (a temporary IPv6 address, CLAT). None of it is a move, so
    /// none of it tears down direct paths.
    @Test func updatesOnTheSamePhysicalNetworkAreNotReported() async throws {
        let (source, watcher, count) = await makeWatcher()
        defer { watcher.stop() }
        let both = NetworkPathSnapshot(satisfied: true, interfaces: ["en0:wifi", "en7:wiredEthernet"],
                                       gateways: ["192.168.1.1:0", "fe80::1%en0:0"])
        source.push(both)
        var reordered = both
        reordered.interfaces = ["en0:wifi", "en7:wiredEthernet"]
        reordered.gateways = ["fe80::1%en0:0", "192.168.1.1:0"]
        source.push(reordered)
        var flags = both
        flags.supportsIPv6 = true
        flags.supportsIPv4 = false
        source.push(flags)
        try await settle()
        #expect(count.withLock { $0 } == 0)

        // The preferred interface changing is a move.
        var primary = both
        primary.interfaces = ["en7:wiredEthernet", "en0:wifi"]
        source.push(primary)
        #expect(await eventually { count.withLock { $0 } == 1 })
    }

    @Test func theReasonNamesWhatMoved() {
        #expect(otherWiFi.changes(from: wifi) == "gateways")
        #expect(ethernet.changes(from: wifi) == "interfaces en0:wifi -> en7:wiredEthernet,en0:wifi; gateways")
        #expect(wifi.sameNetwork(as: wifi) && !otherWiFi.sameNetwork(as: wifi))
    }

    /// Two Wi-Fi networks behind routers with the same address, or a new
    /// DHCP lease: only the interface addresses tell them apart. A new
    /// temporary IPv6 address in the same /64 is the same network.
    @Test func aNewAddressBehindTheSameGatewayIsReported() async throws {
        let (source, watcher, count) = await makeWatcher()
        defer { watcher.stop() }
        var home = wifi
        home.addresses = ["en0 192.168.1.20", "en0 2001:db8:1:2::/64"]
        source.push(home)
        var rotated = home
        rotated.addresses = ["en0 2001:db8:1:2::/64", "en0 192.168.1.20"]
        source.push(rotated)
        try await settle()
        #expect(count.withLock { $0 } == 0)

        var cafe = home
        cafe.addresses = ["en0 192.168.1.57", "en0 2001:db8:77:1::/64"]
        source.push(cafe)
        #expect(await eventually { count.withLock { $0 } == 1 })
        #expect(cafe.changes(from: home) == "addresses")
    }

    @Test func interfaceAddressKeys() {
        #expect(InterfaceAddresses.key(name: "en0", address: [192, 168, 1, 20]) == "en0 192.168.1.20")
        #expect(InterfaceAddresses.key(name: "en0", address: [169, 254, 3, 4]) == nil)
        let temporary: [UInt8] = [0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0xaa, 0xaa, 0, 0, 0, 0, 0, 1]
        let other: [UInt8] = [0x20, 0x01, 0x0d, 0xb8, 0, 1, 0, 2, 0xbb, 0xbb, 0, 0, 0, 0, 0, 2]
        #expect(InterfaceAddresses.key(name: "en0", address: temporary) == "en0 2001:db8:1:2::/64")
        #expect(InterfaceAddresses.key(name: "en0", address: other) == InterfaceAddresses.key(name: "en0", address: temporary))
        let linkLocal: [UInt8] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]
        #expect(InterfaceAddresses.key(name: "en0", address: linkLocal) == nil)
        // The live table: loopback is the one interface every Mac has.
        #expect(InterfaceAddresses.read(["lo0"]).contains("lo0 127.0.0.1"))
        #expect(InterfaceAddresses.read([]).isEmpty)
    }

    @Test func stopDropsAChangeStillSettling() async throws {
        let (source, watcher, count) = await makeWatcher()
        source.push(wifi)
        source.push(ethernet)
        watcher.stop()
        try await settle()
        #expect(count.withLock { $0 } == 0)
        #expect(source.isCancelled)
    }

    /// The real source reports the current path again after a cancel: a
    /// cancelled `NWPathMonitor` cannot start again, so the session's second
    /// start would otherwise watch nothing.
    @Test func theSystemSourceStartsAgainAfterCancel() async throws {
        let source = SystemNetworkPathSource()
        let queue = DispatchQueue(label: "test.path")
        for _ in 0..<2 {
            let updates = OSAllocatedUnfairLock(initialState: 0)
            queue.sync { source.start(queue: queue) { _ in updates.withLock { $0 += 1 } } }
            #expect(await eventually { updates.withLock { $0 } > 0 })
            queue.sync { source.cancel() }
        }
    }
}
