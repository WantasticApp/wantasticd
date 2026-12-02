import Darwin
import Foundation
import os
import Testing
@testable import WantasticTunnel

@Suite struct TunnelConfigurationTests {
    @Test func configFromOptions() {
        #expect(TunnelConfiguration.config(options: ["config": "from-options" as NSString]) == "from-options")
        #expect(TunnelConfiguration.config(options: ["config": Data("as-data".utf8) as NSData]) == "as-data")
    }

    /// Without a config option the core reads its own config.conf.
    @Test func noOptionLeavesTheConfigToTheCore() {
        #expect(TunnelConfiguration.config(options: nil) == "")
        #expect(TunnelConfiguration.config(options: [:]) == "")
        #expect(TunnelConfiguration.config(options: ["config": NSNumber(value: 1)]) == "")
        #expect(TunnelConfiguration.config(options: ["config": Data([0xFF]) as NSData]) == "")
    }
}

@Suite struct TunnelFileDescriptorTests {
    @Test func ordinarySocketsAreNotUtun() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        #expect(TunnelFileDescriptor.interfaceName(of: fds[0]) == nil)
        #expect(TunnelFileDescriptor.interfaceName(of: -1) == nil)
    }

    @Test func noUtunOutsideAnExtension() {
        #expect(TunnelFileDescriptor.find() == nil)
    }
}

/// GoCoreEngine over the stub symbols in CoreSymbolStubs.swift. Serialized:
/// the engine and the stubs are one per process.
@Suite(.serialized) struct GoCoreEngineTests {
    private let engine = GoCoreEngine.shared

    init() { CoreStub.reset() }

    private var stub: CoreStub.State { CoreStub.state.withLockUnchecked { $0 } }

    @Test func startErrorMessage() {
        #expect(GoCoreEngine.errorMessage(#"{"error":"no account"}"#) == "no account")
        #expect(GoCoreEngine.errorMessage("plain failure") == "plain failure")
    }

    @Test func startPassesItsArgumentsAndNullIsSuccess() throws {
        try engine.start(config: #"{"id":"a"}"#, tunFD: 7, stateDir: "/tmp/group")
        #expect(stub.calls == [#"start {"id":"a"} 7 /tmp/group"#])
        #expect(stub.returned.isEmpty)
    }

    @Test func startErrorBecomesStartFailedAndIsFreed() {
        CoreStub.state.withLockUnchecked { $0.startReply = #"{"error":"no account"}"# }
        #expect(throws: CoreEngineError.startFailed("no account")) {
            try engine.start(config: "", tunFD: 3, stateDir: "/tmp")
        }
        #expect(stub.returned.count == 1)
        #expect(stub.freed == stub.returned)
    }

    @Test func repliesAreCopiedAndFreedOnce() {
        CoreStub.state.withLockUnchecked { s in
            s.requestReply = #"{"ok":true}"#
            s.settingsReply = contractExample
        }
        #expect(engine.request(#"{"op":"status"}"#) == #"{"ok":true}"#)
        #expect(engine.networkSettings() == contractExample)
        #expect(stub.calls == [#"request {"op":"status"}"#, "network_settings"])
        #expect(stub.returned.count == 2)
        #expect(stub.freed == stub.returned)
    }

    @Test func noReplyIsNil() {
        #expect(engine.request(#"{"op":"ping"}"#) == nil)
        #expect(engine.networkSettings() == nil)
        #expect(stub.freed.isEmpty)
    }

    @Test func stopCallsTheCore() {
        engine.stop()
        #expect(stub.calls == ["stop"])
    }

    @Test func eventsReachTheHandlerOnlyWhileOneIsSet() {
        let received = OSAllocatedUnfairLock(initialState: [CoreEvent]())
        engine.setEventHandler { event in received.withLock { $0.append(event) } }
        engine.setEventHandler { event in received.withLock { $0.append(event) } }
        // The C callback is registered once for the process.
        #expect(stub.registrations == 1)

        CoreStub.fire("settings")
        CoreStub.fire("bogus")
        CoreStub.fire("state")
        #expect(received.withLock { $0 } == [.settings, .state])

        engine.setEventHandler(nil)
        CoreStub.fire("settings")
        #expect(received.withLock { $0 } == [.settings, .state])
    }
}
