// The iPhone/iPad device pages' link to the app (MAC_MAIN_WINDOW.md
// section 9): the tunnel's facts and the tools' system hooks. The app's
// model implements it beside ConsoleHost; the UI fixtures replace every
// network-touching part.
#if os(iOS)
import SwiftUI
import UIKit
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticTerminal

/// A device as this iPhone's tunnel sees it (joined by public key).
public struct DeviceTunnelPeer: Sendable, Equatable {
    public var ip: String
    /// The path in words ("Direct", "Relay"), localized; empty when unknown.
    public var path: String

    public init(ip: String, path: String) {
        self.ip = ip
        self.path = path
    }
}

/// One echo from this iPhone through its tunnel.
public struct DevicePingReply: Sendable, Equatable {
    public var rttMs: Double?
    public var path: String?
    public var error: String?

    public init(rttMs: Double?, path: String? = nil, error: String? = nil) {
        self.rttMs = rttMs
        self.path = path
        self.error = error
    }
}

@MainActor
public protocol ConsoleDeviceHost: AnyObject {
    /// "iPhone" or "iPad", for "From this iPhone".
    var deviceWord: String { get }
    /// The console calls a device page makes.
    func deviceAPI(for session: ConsoleSession) -> any DeviceAPI
    /// The remote-access state of this session's device pages.
    var deviceTools: DeviceToolsState { get }
    var tunnelIsUp: Bool { get }
    /// The tunnel's view of a device; nil when it is not a peer of this
    /// iPhone's tunnel (another account, or not joined yet).
    func tunnelPeer(publicKey: String) -> DeviceTunnelPeer?
    /// The account this iPhone's VPN is signed in to.
    var vpnAccountName: String? { get }
    /// Whether a console device is in this iPhone's VPN account
    /// (AccountIdentity); unknown never blocks.
    func accountMatch(publicKey: String, address: String) -> AccountMatch
    func connectTunnel() async
    /// One echo, 1 s timeout.
    func pingFromHere(ip: String) async -> DevicePingReply
    /// Traceroute from this iPhone (ICMP datagram sockets).
    func traceroute(to address: String) -> AsyncThrowingStream<TraceHop, Error>
    /// The SSH stores: saved host keys (a file) and secrets (the Keychain).
    var knownHosts: KnownHostsStore { get }
    var sshSecrets: any SSHSecretStore { get }
    /// A new SSH shell for a terminal (the real swift-nio-ssh session).
    func makeSSHSession(_ config: SSHSession.Config) -> any SSHShellSession
}

extension ConsoleSession {
    /// The app's device-page hooks (the iOS app's model).
    @MainActor
    var deviceHost: (any ConsoleDeviceHost)? { host as? any ConsoleDeviceHost }
}

/// What a device page needs on every screen: the session, the host, the
/// strings and the device-page model once the device is known.
@MainActor
struct DeviceContext {
    let session: ConsoleSession
    let host: any ConsoleDeviceHost
    let d: DeviceStrings

    /// Section 8.5 for one device.
    func access(_ peer: Peer) -> DirectAccess {
        DirectAccess.evaluate(tunnelUp: host.tunnelIsUp,
                              account: host.accountMatch(publicKey: peer.publicKey, address: peer.assignedIp),
                              deviceOnline: peer.isOnline, deviceName: peer.displayName,
                              hasAddress: !peer.assignedIp.isEmpty, vpnAccountName: host.vpnAccountName)
    }

    /// The "couldn't confirm the account" note for a tool that may run.
    func accountWarning(_ peer: Peer) -> String? {
        d.warning(access(peer), account: host.accountMatch(publicKey: peer.publicKey, address: peer.assignedIp))
    }

    /// The address to reach the device at through this iPhone's tunnel.
    func address(_ peer: Peer) -> String {
        LaunchTargets.bareAddress(host.tunnelPeer(publicKey: peer.publicKey)?.ip.nilIfEmptyDP ?? peer.assignedIp)
    }

    func endpoints(_ peer: Peer) -> [RemoteEndpoint] {
        host.deviceTools.endpoints(publicKey: peer.publicKey)
    }

    func webChoice(_ peer: Peer) -> WebPortPicker.Choice? {
        WebPortPicker.choose(ports: peer.discoveredPorts, family: peer.fingerprint?.osFamily ?? peer.deviceFamily)
    }

    func symbol(_ peer: Peer) -> String {
        let f = (peer.fingerprint?.osFamily ?? peer.deviceFamily).lowercased() + " " + peer.deviceFamily.lowercased()
        if f.contains("mac") || f.contains("darwin") { return "laptopcomputer" }
        if f.contains("windows") { return "pc" }
        if f.contains("ios") || f.contains("android") { return "iphone" }
        if f.contains("routeros") || f.contains("openwrt") || f.contains("router") { return "wifi.router" }
        if f.contains("linux") { return "server.rack" }
        return "desktopcomputer"
    }

    func errorText(_ raw: String) -> String {
        switch raw {
        case "timeout": return d("state.timeout")
        case "offline": return d("state.offline")
        default: return raw
        }
    }
}

extension String {
    var nilIfEmptyDP: String? { isEmpty ? nil : self }
}

/// The device pages' strings, keyed to the console's language and device.
extension ConsoleSession {
    @MainActor
    func deviceStrings(_ host: any ConsoleDeviceHost) -> DeviceStrings {
        DeviceStrings(strings.language, here: host.deviceWord)
    }
}

/// Opening other apps (Screen Share, Remote Desktop) with honest fallbacks.
@MainActor
enum DeviceLauncher {
    static func canOpen(_ url: URL?) -> Bool {
        guard let url else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    static func open(_ url: URL?, failed: @escaping @MainActor () -> Void) {
        guard let url else { return failed() }
        UIApplication.shared.open(url) { ok in
            if !ok { Task { @MainActor in failed() } }
        }
    }
}
#endif
