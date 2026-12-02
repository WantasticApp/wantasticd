import Foundation
import Observation

/// The app's side of the tunnel: loads the VPN configuration, starts and
/// stops the packet tunnel extension, sends it the core's requests (CONTRACT
/// A.6) and keeps a polled copy of its status for the menu.
///
/// While the extension is not running there is no core to ask; `status` is
/// then the core's last known state with the tunnel marked down, so the menu
/// reads "Disconnected" and offers Connect, as the daemon's tray did while the
/// service ran but the tunnel was off.
@Observable
@MainActor
public final class TunnelController {
    /// The core's last status; nil when there is no tunnel configuration or
    /// the running extension does not answer (the tray's "daemon down").
    public private(set) var status: StatusResponse?
    /// The VPN connection's state.
    public private(set) var tunnelStatus: TunnelStatus = .invalid
    /// Why the configuration could not be loaded, if it could not.
    public private(set) var loadError: String?
    /// The accounts on this device, as last read.
    public private(set) var accounts: [Account] = []

    /// The menu is showing: status is polled every second, and every
    /// `idlePollInterval` otherwise (only the icon shows then).
    public var isMenuOpen = false {
        didSet {
            if isMenuOpen != oldValue, pollTask != nil { startPolling() }
        }
    }

    public static let openPollInterval: Duration = .seconds(1)
    public static let idlePollInterval: Duration = .seconds(4)

    /// The current polling period.
    public var pollInterval: Duration {
        isMenuOpen ? Self.openPollInterval : Self.idlePollInterval
    }

    /// Bounds on one request: status answers at once; actions that wait on
    /// the network (connect, exit node, ping) get longer, as in the tray's
    /// localhost client.
    public static let statusTimeout: Duration = .seconds(3)
    public static let actionTimeout: Duration = .seconds(45)
    /// How long Connect waits for the extension to come up.
    public static let startTimeout: Duration = .seconds(30)
    /// How long a start may still read "disconnected" before the system
    /// reports it connecting: the status arrives by notification, after
    /// `startVPNTunnel` returns.
    public static let startGrace: Duration = .seconds(2)
    /// How long Quit waits for the tunnel to stop.
    public static let stopTimeout: Duration = .seconds(3)
    /// The step of the start and stop waits.
    static let waitStep: Duration = .milliseconds(100)

    @ObservationIgnored private let loader: @MainActor () async throws -> any TunnelManaging
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var tunnel: (any TunnelManaging)?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    // What the core last reported, kept for the synthesized status while
    // the tunnel is down.
    @ObservationIgnored private var lastKnown: StatusResponse?

    /// `loader` loads or creates the tunnel configuration (by default the
    /// system's); `sleep` paces the polling and the start and stop waits
    /// (tests step it by hand).
    public init(loader: @escaping @MainActor () async throws -> any TunnelManaging = { try await SystemTunnel.loadOrCreate() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.loader = loader
        self.sleep = sleep
    }

    // MARK: Configuration and lifecycle

    /// Loads (or creates) the tunnel configuration. Safe to call again after
    /// a failure.
    public func load() async {
        if tunnel != nil { return }
        do {
            let t = try await loader()
            tunnel = t
            loadError = nil
            tunnelStatus = t.status
            t.onStatusChange = { [weak self] s in self?.tunnelChanged(s) }
        } catch {
            loadError = error.localizedDescription
            tunnelStatus = .invalid
        }
        await refresh()
    }

    private func tunnelChanged(_ s: TunnelStatus) {
        tunnelStatus = s
        Task { await self.refresh() }
    }

    /// Brings the tunnel up: starts the extension if it is not running, then
    /// makes sure the core's device is connected. Returns the core's notice.
    @discardableResult
    public func connect() async throws -> String {
        guard var tunnel = try await loadedTunnel() else { throw ControlError.notInstalled(loadError ?? "") }
        if tunnel.status == .disconnecting {
            // Starting during a stop is lost when the stop completes.
            try await waitUntilDown(tunnel, timeout: Self.startTimeout)
        }
        if !tunnel.status.isUp {
            if tunnel.status != .connecting {
                do {
                    try await tunnel.start()
                } catch ControlError.configurationGone {
                    // Removed or replaced in System Settings since launch:
                    // load (or create) it again and retry once.
                    drop(tunnel)
                    guard let fresh = try await loadedTunnel() else { throw ControlError.notInstalled(loadError ?? "") }
                    tunnel = fresh
                    try await tunnel.start()
                }
            }
            tunnelStatus = tunnel.status
            try await waitUntilUp(tunnel)
        }
        await refresh()
        if let st = status, st.running, st.deviceRunning { return "" }
        return try await control(.connect)
    }

    /// Takes the tunnel down by stopping the extension (the core stops with it).
    public func disconnect() {
        guard let tunnel else { return }
        tunnel.stop()
        tunnelStatus = tunnel.status
    }

    /// Stops the tunnel and waits until the system reports it stopped, at
    /// most timeout. For Quit, so the VPN is down before the app exits.
    public func disconnectAndWait(timeout: Duration = stopTimeout) async {
        guard let tunnel else { return }
        disconnect()
        try? await waitUntilDown(tunnel, timeout: timeout)
        tunnelStatus = tunnel.status
    }

    private func loadedTunnel() async throws -> (any TunnelManaging)? {
        if tunnel == nil { await load() }
        return tunnel
    }

    /// Forgets a configuration that no longer exists.
    private func drop(_ t: any TunnelManaging) {
        t.onStatusChange = nil
        if tunnel === t { tunnel = nil }
    }

    /// Waits until the extension answers. A start the system has not picked
    /// up yet still reads "disconnected" for up to startGrace; once it was
    /// seen starting, falling back to disconnected means it failed.
    private func waitUntilUp(_ tunnel: any TunnelManaging) async throws {
        var waited: Duration = .zero
        var seenStarting = false
        while !tunnel.status.isUp {
            if waited >= Self.startTimeout { throw ControlError.startTimedOut }
            switch tunnel.status {
            case .disconnected, .invalid:
                if seenStarting || waited >= Self.startGrace { throw ControlError.tunnelNotRunning }
            default:
                seenStarting = true
            }
            try await sleep(Self.waitStep)
            waited += Self.waitStep
        }
        tunnelStatus = tunnel.status
    }

    /// Waits until the extension has stopped, at most timeout.
    private func waitUntilDown(_ tunnel: any TunnelManaging, timeout: Duration) async throws {
        var waited: Duration = .zero
        while tunnel.status != .disconnected && tunnel.status != .invalid {
            if waited >= timeout { throw ControlError.timedOut }
            try await sleep(Self.waitStep)
            waited += Self.waitStep
        }
    }

    // MARK: Polling

    /// Polls status until `stopPolling`, at `pollInterval`. Opening or
    /// closing the menu restarts it, so the menu is fresh the moment it opens.
    public func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let interval = self.pollInterval
                let sleep = self.sleep
                do { try await sleep(interval) } catch { return }
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Re-reads the core's status (or synthesizes it while the tunnel is down).
    public func refresh() async {
        guard let tunnel else {
            status = nil
            return
        }
        tunnelStatus = tunnel.status
        guard tunnel.status.isUp else {
            status = offlineStatus()
            return
        }
        do {
            let st = try await fetchStatus()
            status = st
            lastKnown = st
        } catch is CancellationError {
            // Polling stopped mid-read; the last status still stands.
        } catch {
            status = nil
        }
    }

    /// The status shown while the extension is down: the settings the core
    /// last reported, with the tunnel off and nothing live. Before the core
    /// was ever read, exit-node state is empty rather than missing, which
    /// would read as a core too old to support it.
    private func offlineStatus() -> StatusResponse {
        var st = StatusResponse(running: true, deviceRunning: false, exitNodeState: ExitNodeStatus())
        if let last = lastKnown {
            st.localAccess = last.localAccess
            st.pubKey = last.pubKey
            st.version = last.version
            st.claim = last.claim
            if var exit = last.exitNodeState {
                exit.using = nil
                exit.candidates = []
                exit.users = []
                st.exitNodeState = exit
            }
        }
        return st
    }

    // MARK: Requests

    /// Sends one request and returns the raw reply after checking the
    /// envelope. Ops other than status and ping fail on `ok: false`.
    public func send(_ request: ProviderRequest, timeout: Duration = actionTimeout) async throws -> Data {
        guard let tunnel, tunnel.status.isUp else { throw ControlError.tunnelNotRunning }
        let body = try JSONEncoder().encode(request)
        let reply = try await tunnel.messaging.send(body, timeout: timeout)
        guard let envelope = try? JSONDecoder().decode(ControlReply.self, from: reply) else {
            throw ControlError.badReply
        }
        switch request.op {
        case .status, .ping:
            // These answer with their own error field, as the daemon's GET
            // endpoints do; ping reports it in PingResponse.error.
            if request.op == .status, !envelope.error.isEmpty { throw ControlError.refused(envelope.error) }
        default:
            if !envelope.ok { throw ControlError.refused(envelope.error.isEmpty ? "failed" : envelope.error) }
        }
        return reply
    }

    /// Sends request and decodes its reply as T.
    public func send<T: Decodable>(_ request: ProviderRequest, as: T.Type,
                                   timeout: Duration = actionTimeout) async throws -> T {
        let reply = try await send(request, timeout: timeout)
        do {
            return try JSONDecoder().decode(T.self, from: reply)
        } catch {
            throw ControlError.badReply
        }
    }

    /// A state-changing op; returns the core's notice ("" when none).
    @discardableResult
    public func control(_ request: ProviderRequest) async throws -> String {
        try await send(request, as: ControlReply.self).notice
    }

    public func fetchStatus() async throws -> StatusResponse {
        try await send(.status, as: StatusResponse.self, timeout: Self.statusTimeout)
    }

    public func exitStatus() async throws -> ExitNodeResponse {
        try await send(.exitStatus, as: ExitNodeResponse.self, timeout: Self.statusTimeout)
    }

    /// Turns sharing this device as an exit node on or off.
    @discardableResult
    public func setExitOffer(_ enabled: Bool) async throws -> String {
        try await control(.exitOffer(enabled))
    }

    /// Sends all traffic through the exit node at ip. The core waits up to
    /// waitMs for it to turn active, so the reply can say "active" instead of
    /// "pending" when a direct path is already up.
    @discardableResult
    public func jumpTo(ip: String, waitMs: Int = 5000) async throws -> String {
        try await control(.exitJumpTo(ip: ip, waitMs: waitMs))
    }

    /// Stops using an exit node: normal routing.
    @discardableResult
    public func comeBack() async throws -> String {
        try await control(.exitComeback)
    }

    /// Shares (or stops sharing) this device's local networks with the
    /// other devices of the network.
    @discardableResult
    public func setLocalAccess(_ enabled: Bool) async throws -> String {
        let notice = try await control(.localAccess(enabled))
        status?.localAccess = enabled
        lastKnown?.localAccess = enabled
        return notice
    }

    /// Pings ip, or every peer when ip is nil.
    public func ping(ip: String? = nil, count: Int, intervalMs: Int? = nil, timeoutMs: Int? = nil) async throws
        -> PingResponse {
        try await send(.ping(ip: ip, count: count, intervalMs: intervalMs, timeoutMs: timeoutMs),
                       as: PingResponse.self)
    }

    @discardableResult
    public func listAccounts() async throws -> AccountsResponse {
        try await accountsCall(.accounts, timeout: Self.statusTimeout)
    }

    @discardableResult
    public func addAccount(name: String? = nil, server: String? = nil) async throws -> AccountsResponse {
        try await accountsCall(.accountsAdd(name: name, server: server))
    }

    @discardableResult
    public func useAccount(id: String) async throws -> AccountsResponse {
        try await accountsCall(.accountsUse(id: id))
    }

    @discardableResult
    public func removeAccount(id: String) async throws -> AccountsResponse {
        try await accountsCall(.accountsRemove(id: id))
    }

    @discardableResult
    public func renameAccount(id: String, name: String) async throws -> AccountsResponse {
        try await accountsCall(.accountsRename(id: id, name: name))
    }

    private func accountsCall(_ request: ProviderRequest, timeout: Duration = actionTimeout) async throws
        -> AccountsResponse {
        let resp = try await send(request, as: AccountsResponse.self, timeout: timeout)
        accounts = resp.accounts
        return resp
    }
}
