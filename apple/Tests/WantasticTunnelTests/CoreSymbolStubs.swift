import Foundation
import os

// Stand-ins for the libwantastic.a symbols GoCoreEngine calls, so the test
// bundle links without the Go archive. They serve canned replies and record
// what GoCoreEngine does with them; only GoCoreEngineTests drive them (the
// other tests use FakeCoreEngine).

enum CoreStub {
    struct State {
        var startReply: String?
        var requestReply: String?
        var settingsReply: String?
        var calls: [String] = []
        /// Addresses of the strings handed to GoCoreEngine, and of those it
        /// freed with `wt_free`.
        var returned: [Int] = []
        var freed: [Int] = []
        /// Kept across `reset`, like the core keeps it for the process.
        var callback: (@convention(c) (UnsafePointer<CChar>?) -> Void)?
        var registrations = 0
    }

    static let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Clears replies and records; the registered callback stays.
    static func reset() {
        state.withLockUnchecked { s in
            s = State(callback: s.callback, registrations: s.registrations)
        }
    }

    /// A copy of `text` the caller must free with `wt_free`, as the core
    /// returns its strings.
    static func handOut(_ text: String?) -> UnsafeMutablePointer<CChar>? {
        guard let text, let p = strdup(text) else { return nil }
        state.withLockUnchecked { $0.returned.append(Int(bitPattern: p)) }
        return p
    }

    /// Calls the registered callback the way the core does.
    static func fire(_ kind: String) {
        guard let callback = state.withLockUnchecked({ $0.callback }) else { return }
        kind.withCString { callback($0) }
    }

    fileprivate static func string(_ p: UnsafePointer<CChar>?) -> String {
        p.map { String(cString: $0) } ?? "nil"
    }
}

@_cdecl("wt_start")
func stubStart(_ config: UnsafePointer<CChar>?, _ fd: Int32, _ stateDir: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let reply = CoreStub.state.withLockUnchecked { s in
        s.calls.append("start \(CoreStub.string(config)) \(fd) \(CoreStub.string(stateDir))")
        return s.startReply
    }
    return CoreStub.handOut(reply)
}

@_cdecl("wt_stop")
func stubStop() {
    CoreStub.state.withLockUnchecked { $0.calls.append("stop") }
}

@_cdecl("wt_request")
func stubRequest(_ json: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let reply = CoreStub.state.withLockUnchecked { s in
        s.calls.append("request \(CoreStub.string(json))")
        return s.requestReply
    }
    return CoreStub.handOut(reply)
}

@_cdecl("wt_network_settings")
func stubNetworkSettings() -> UnsafeMutablePointer<CChar>? {
    let reply = CoreStub.state.withLockUnchecked { s in
        s.calls.append("network_settings")
        return s.settingsReply
    }
    return CoreStub.handOut(reply)
}

@_cdecl("wt_set_event_callback")
func stubSetEventCallback(_ cb: (@convention(c) (UnsafePointer<CChar>?) -> Void)?) {
    CoreStub.state.withLockUnchecked { s in
        s.callback = cb
        s.registrations += 1
    }
}

@_cdecl("wt_free")
func stubFree(_ p: UnsafeMutablePointer<CChar>?) {
    CoreStub.state.withLockUnchecked { $0.freed.append(Int(bitPattern: p)) }
    free(p)
}
