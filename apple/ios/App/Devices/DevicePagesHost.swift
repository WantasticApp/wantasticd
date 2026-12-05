import Foundation
import UIKit
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticTerminal

/// The SSH stores: saved host keys in the App Group (a public key, not a
/// secret), passwords and the key in the Keychain only.
struct TerminalStores {
    let knownHosts: KnownHostsStore
    let secrets: any SSHSecretStore
}

/// The console's device pages ask the app for the tunnel's facts and the
/// tools' system hooks (WantasticConsole/iOS/DevicePagesHost.swift). In the
/// UI fixtures nothing here touches the network: the check, ping,
/// traceroute and SSH are answered by DevicePagesFixtures.swift.
extension AppModel: ConsoleDeviceHost {
    var deviceWord: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    func deviceAPI(for session: ConsoleSession) -> any DeviceAPI {
        #if DEBUG
        if fixture != nil { return FixtureDeviceAPI() }
        #endif
        return LiveDeviceAPI(connection: session.services.connection, downloads: session.snapshotDownloads)
    }

    var tunnelIsUp: Bool { controller.tunnelStatus.isUp }

    func tunnelPeer(publicKey: String) -> DeviceTunnelPeer? {
        guard !publicKey.isEmpty, let p = controller.status?.peers.first(where: { WireGuardKey.same($0.publicKey, publicKey) }) else {
            return nil
        }
        let badge = PeerBadge.of(p, lastPing: pingResults[p.assignedIP])
        return DeviceTunnelPeer(ip: p.assignedIP, path: strings(badge.titleKey))
    }

    var vpnAccountName: String? { activeAccountName }

    /// AccountIdentity for one console device: this iPhone's tunnel peers,
    /// the console's list of the account's devices (does it hold this
    /// iPhone?), then the overlay subnet. Unknown never blocks.
    func accountMatch(publicKey: String, address: String) -> AccountMatch {
        let mine = devicePublicKey ?? ""
        let inConsole = console?.phase == .signedIn && !mine.isEmpty
            && consoleDeviceIDs[WireGuardKey.canonical(mine)] != nil
        return AccountIdentity.match(devicePublicKey: publicKey, deviceAddress: address,
                                     tunnelPeerKeys: controller.status?.peers.map(\.publicKey) ?? [],
                                     thisMacInConsoleAccount: inConsole,
                                     vpnTenant: controller.accounts.first(where: \.active)?.name,
                                     consoleTenantID: nil, thisMacAddresses: controller.status?.ips ?? [])
    }

    func connectTunnel() async { await connect() }

    func pingFromHere(ip: String) async -> DevicePingReply {
        guard controller.tunnelStatus.isUp else { return DevicePingReply(rttMs: nil, error: DeviceStrings(consoleStrings.language, here: deviceWord)("tools.connectFirst")) }
        do {
            let reply = try await controller.ping(ip: ip, count: 1, timeoutMs: 1000)
            let r = reply.results.first
            return DevicePingReply(rttMs: (r?.received ?? 0) > 0 ? r?.avgMs : nil, path: r?.path,
                                   error: reply.error.isEmpty ? nil : reply.error)
        } catch {
            return DevicePingReply(rttMs: nil, error: error.localizedDescription)
        }
    }

    func traceroute(to address: String) -> AsyncThrowingStream<TraceHop, Error> {
        #if DEBUG
        if fixture != nil { return DevicePagesFixtures.traceroute(to: address) }
        #endif
        return Traceroute.run(to: address)
    }

    private var terminalStores: TerminalStores {
        if let terminalStoresCache { return terminalStoresCache }
        let stores: TerminalStores
        #if DEBUG
        if fixture != nil {
            stores = TerminalStores(knownHosts: KnownHostsStore(file: nil), secrets: MemorySSHSecretStore())
            terminalStoresCache = stores
            return stores
        }
        #endif
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppIdentity.appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        stores = TerminalStores(knownHosts: KnownHostsStore(file: base.appendingPathComponent("ssh_known_hosts.json")),
                                secrets: KeychainSSHSecretStore())
        terminalStoresCache = stores
        return stores
    }

    var knownHosts: KnownHostsStore { terminalStores.knownHosts }
    var sshSecrets: any SSHSecretStore { terminalStores.secrets }

    func makeSSHSession(_ config: SSHSession.Config) -> any SSHShellSession {
        #if DEBUG
        if fixture != nil {
            // -UITestSSHHost host:port: the real stack against a local sshd.
            if let real = DevicePagesFixtures.realSSHOverride(config) { return SSHSession(config: real) }
            return FixtureSSHSession(config: config)
        }
        #endif
        return SSHSession(config: config)
    }
}
