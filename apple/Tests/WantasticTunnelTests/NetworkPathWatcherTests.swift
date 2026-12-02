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
        let watcher = NetworkPathWatcher(source: source, debounce: .milliseconds(30)) {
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
