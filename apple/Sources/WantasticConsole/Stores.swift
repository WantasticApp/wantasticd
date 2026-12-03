import Foundation
import Observation
import WantasticConsoleAPI
import WantasticKit

/// A screen's data: the last value, when it was fetched, whether it came
/// from the offline cache, a load in progress and the last error. A failed
/// refresh keeps the last value.
public struct Loadable<Value: Sendable>: Sendable {
    public var value: Value?
    public var fetchedAt: Date?
    public var fromCache = false
    public var isLoading = false
    public var error: String?

    public init(value: Value? = nil) {
        self.value = value
    }

    public var isEmptyAndLoading: Bool { value == nil && isLoading }
}

@MainActor
func load<Value: Sendable>(_ current: Loadable<Value>, session: ConsoleSession, key: ReadKey,
                           decode: @Sendable (Data) throws -> Value, fetch: () async throws -> Value) async -> Loadable<Value> {
    var next = current
    do {
        let value = try await fetch()
        next.value = value
        next.fetchedAt = Date()
        next.fromCache = false
        next.error = nil
    } catch is CancellationError {
        // Left the screen.
    } catch {
        session.handle(error)
        next.error = session.strings.message(for: error)
        if next.value == nil, let cached = await session.api.lastGood(key, decode) {
            next.value = cached.value
            next.fetchedAt = cached.savedAt
            next.fromCache = true
        } else if next.value != nil, let e = error as? ConsoleError, e.isTransient {
            next.fromCache = true
        }
    }
    next.isLoading = false
    return next
}

// MARK: - Overview

@MainActor
@Observable
public final class OverviewStore {
    public enum ThisMac: Equatable, Sendable {
        case unknown
        case inAccount(Peer)
        case otherAccount
    }

    public private(set) var summary = Loadable<DashboardSummary>()
    public private(set) var thisMac: ThisMac = .unknown
    /// Online state per device, for live counts.
    @ObservationIgnored private var online: [String: Bool] = [:]
    private let session: ConsoleSession

    public init(session: ConsoleSession) {
        self.session = session
    }

    public func refresh() async {
        let api = session.api
        summary.isLoading = true
        summary = await load(summary, session: session, key: .dashboard, decode: PortalDecode.dashboard) {
            try await api.dashboardSummary()
        }
        await refreshDevices()
    }

    private func refreshDevices() async {
        guard let peers = try? await session.api.peers() else { return }
        online = Dictionary(peers.map { ($0.id, $0.isOnline) }, uniquingKeysWith: { a, _ in a })
        if let key = session.thisMacPublicKey, !key.isEmpty {
            thisMac = peers.first { $0.publicKey == key }.map(ThisMac.inAccount) ?? .otherAccount
        } else {
            thisMac = .unknown
        }
    }

    /// Live: a device going online or offline moves the online count.
    public func apply(_ event: ConsoleEvent) {
        guard let kind = PeerEventKind.parse(event) else { return }
        switch kind {
        case .status(let change):
            if let was = online[change.peerID], was != change.isOnline, var s = summary.value {
                s.peersOnline = max(0, min(s.peersTotal, s.peersOnline + (change.isOnline ? 1 : -1)))
                summary.value = s
            }
            online[change.peerID] = change.isOnline
            if case .inAccount(let peer) = thisMac, peer.id == change.peerID {
                thisMac = .inAccount(peer.applying(change))
            }
        case .changed:
            Task { await refresh() }
        }
    }

    /// Runs while the screen is open: loads, then follows events.
    public func run() async {
        await refresh()
        for await event in session.events() { apply(event) }
    }
}

// MARK: - Devices

/// Sort keys of the device table: Comparable views of a device.
extension Peer {
    public var sortName: String { displayName.lowercased() }
    /// Online first.
    public var sortStatus: Int { isOnline ? 0 : 1 }
    /// 10.0.0.9 before 10.0.0.10.
    public var sortIP: String {
        assignedIp.split(separator: ".").map { part in
            let digits = String(part.prefix { $0.isNumber })
            return String(repeating: "0", count: max(0, 3 - digits.count)) + part
        }.joined(separator: ".")
    }
    public var sortSystem: String { (fingerprint?.summary.isEmpty == false ? fingerprint!.summary : deviceFamily).lowercased() }
    /// Online first, then the most recently seen.
    public var sortLastSeen: Double { isOnline ? -Double.greatestFiniteMagnitude : -(lastSeen?.timeIntervalSince1970 ?? -1e12) }
}

@MainActor
@Observable
public final class DevicesStore {
    public private(set) var peers = Loadable<[Peer]>()
    public var search = ""
    public var sortOrder: [KeyPathComparator<Peer>] = [KeyPathComparator(\Peer.sortName)]
    /// The last failed write, shown as an alert.
    public var actionError: String?
    private let session: ConsoleSession

    public init(session: ConsoleSession) {
        self.session = session
    }

    /// The rows to show: filtered by the search text, sorted, keyed by id.
    public var visible: [Peer] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let all = peers.value ?? []
        let filtered = query.isEmpty ? all : all.filter { peer in
            [peer.displayName, peer.assignedIp, peer.publicKey, peer.endpoint, peer.fingerprint?.summary ?? "",
             peer.deviceFamily, peer.clientType].contains { $0.lowercased().contains(query) }
                || peer.tags.contains { $0.lowercased().contains(query) }
        }
        return filtered.sorted(using: sortOrder + [KeyPathComparator(\Peer.sortName), KeyPathComparator(\Peer.id)])
    }

    public func refresh() async {
        let api = session.api
        peers.isLoading = true
        peers = await load(peers, session: session, key: .peers, decode: PortalDecode.peers) {
            try await api.peers()
        }
    }

    /// Live: a status change updates its row by id.
    public func apply(_ event: ConsoleEvent) {
        guard let kind = PeerEventKind.parse(event) else { return }
        switch kind {
        case .status(let change):
            guard var list = peers.value, let i = list.firstIndex(where: { $0.id == change.peerID }) else { return }
            list[i] = list[i].applying(change)
            peers.value = list
        case .changed(let type, let id):
            // A removed device leaves the table at once (removed here, on
            // its detail page or elsewhere); the refetch confirms it.
            if type == PeerEventKind.removed { peers.value?.removeAll { $0.id == id } }
            Task { await refresh() }
        }
    }

    public func run() async {
        await refresh()
        for await event in session.events() { apply(event) }
    }

    public func rename(_ id: String, to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try await session.api.renamePeer(id: id, name: trimmed)
            if var list = peers.value, let i = list.firstIndex(where: { $0.id == id }) {
                list[i].name = trimmed
                peers.value = list
            }
        } catch {
            session.handle(error)
            actionError = session.strings.message(for: error)
        }
    }

    @discardableResult
    public func remove(_ id: String) async -> Bool {
        do {
            try await session.api.removePeer(id: id)
            peers.value?.removeAll { $0.id == id }
            session.peerRemoved(id)
            return true
        } catch {
            session.handle(error)
            actionError = session.strings.message(for: error)
            return false
        }
    }

    public func isThisMac(_ peer: Peer) -> Bool {
        guard let key = session.thisMacPublicKey, !key.isEmpty else { return false }
        return peer.publicKey == key
    }
}

// MARK: - Device detail

@MainActor
@Observable
public final class DeviceDetailStore {
    public let peerID: String
    public private(set) var peer = Loadable<Peer>()
    public private(set) var stats = Loadable<PeerStats>()
    public private(set) var pinging = false
    public private(set) var pingResult: String?
    public var notesDraft = ""
    public var editingNotes = false
    public private(set) var savingNotes = false
    public var actionError: String?
    private let session: ConsoleSession

    public init(peerID: String, session: ConsoleSession) {
        self.peerID = peerID
        self.session = session
    }

    public func refresh() async {
        let api = session.api
        let id = peerID
        async let peerLoad: Void = loadPeer(api, id)
        async let statsLoad: Void = loadStats(api, id)
        _ = await (peerLoad, statsLoad)
    }

    private func loadPeer(_ api: any PortalAPI, _ id: String) async {
        peer.isLoading = true
        peer = await load(peer, session: session, key: .peer(id), decode: PortalDecode.peer) {
            try await api.peer(id: id)
        }
        if !editingNotes { notesDraft = peer.value?.notes ?? "" }
    }

    private func loadStats(_ api: any PortalAPI, _ id: String) async {
        stats.isLoading = true
        stats = await load(stats, session: session, key: .peerStats(id), decode: PortalDecode.peerStats) {
            try await api.peerStats(id: id)
        }
    }

    /// Runs while the page is open: subscribes to the device's live
    /// updates (`subscribe_peer`), loads, follows events and unsubscribes
    /// when the page closes.
    public func run() async {
        await session.api.subscribe(peerID: peerID)
        await refresh()
        for await event in session.events() { apply(event) }
        // The page closed and this task is cancelled: send the unsubscribe
        // from a task of its own so the frame still goes out.
        let api = session.api
        let id = peerID
        Task { await api.unsubscribe(peerID: id) }
    }

    public func apply(_ event: ConsoleEvent) {
        guard let kind = PeerEventKind.parse(event) else { return }
        switch kind {
        case .status(let change) where change.peerID == peerID:
            if let p = peer.value { peer.value = p.applying(change) }
            if var s = stats.value {
                s.isOnline = change.isOnline
                if let rx = change.rxBytes { s.rxBytes = rx }
                if let tx = change.txBytes { s.txBytes = tx }
                stats.value = s
            }
        case .changed(let type, let id) where id == peerID && type != PeerEventKind.removed:
            Task { await refresh() }
        default:
            break
        }
    }

    public func rename(to name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try await session.api.renamePeer(id: peerID, name: trimmed)
            peer.value?.name = trimmed
        } catch {
            session.handle(error)
            actionError = session.strings.message(for: error)
        }
    }

    public func saveNotes() async {
        savingNotes = true
        defer { savingNotes = false }
        do {
            try await session.api.setPeerNotes(id: peerID, notes: notesDraft)
            peer.value?.notes = notesDraft
            editingNotes = false
        } catch {
            session.handle(error)
            actionError = session.strings.message(for: error)
        }
    }

    public func setAlert(_ enabled: Bool) async {
        let before = peer.value?.notificationEnabled
        peer.value?.notificationEnabled = enabled
        do {
            let now = try await session.api.setPeerNotification(id: peerID, enabled: enabled)
            peer.value?.notificationEnabled = now
        } catch {
            if let before { peer.value?.notificationEnabled = before }
            session.handle(error)
            actionError = session.strings.message(for: error)
        }
    }

    public func ping() async {
        guard !pinging else { return }
        pinging = true
        pingResult = nil
        defer { pinging = false }
        let s = session.strings
        do {
            let r = try await session.api.ping(id: peerID, count: 4)
            pingResult = r.received == 0 ? s("detail.pingNone")
                : s("detail.pingResult", ["received": "\(r.received)", "sent": "\(r.sent)",
                                          "ms": String(format: "%.1f", r.averageMs)])
        } catch {
            session.handle(error)
            pingResult = s.message(for: error)
        }
    }

    /// Whether this device is the Mac the app runs on.
    public var isThisMac: Bool {
        guard let key = session.thisMacPublicKey, !key.isEmpty, let peer = peer.value else { return false }
        return peer.publicKey == key
    }

    public func remove() async -> Bool {
        do {
            try await session.api.removePeer(id: peerID)
            // The Devices table and the overview drop it without waiting
            // for the server's event.
            session.peerRemoved(peerID)
            return true
        } catch {
            session.handle(error)
            actionError = session.strings.message(for: error)
            return false
        }
    }
}

// MARK: - Account and billing

@MainActor
@Observable
public final class AccountStore {
    public private(set) var account = Loadable<AccountInfo>()
    public private(set) var subscription = Loadable<SubscriptionStatus>()
    private let session: ConsoleSession

    public init(session: ConsoleSession) {
        self.session = session
    }

    public func refresh() async {
        let api = session.api
        account.isLoading = true
        account = await load(account, session: session, key: .account, decode: PortalDecode.account) {
            try await api.account()
        }
        subscription.isLoading = true
        subscription = await load(subscription, session: session, key: .subscription, decode: PortalDecode.subscription) {
            try await api.subscription()
        }
    }
}

/// The "Delete account…" sheet (App Review 5.1.1(v)). The server erases the
/// session's own account, allows 5 password attempts per 15 minutes and
/// closes the socket about 3 s after success.
@MainActor
@Observable
public final class AccountDeletion {
    public let email: String
    public let passwordless: Bool
    public var typedEmail = ""
    public var password = ""
    public private(set) var deleting = false
    public private(set) var error: String?
    /// After a failure the deletion page of the web console is offered:
    /// until the server side is deployed the native call fails.
    public private(set) var offerBrowser = false
    let session: ConsoleSession

    public init(account: AccountInfo, session: ConsoleSession) {
        email = account.deletionEmail
        passwordless = account.passwordless
        self.session = session
    }

    public var emailMatches: Bool {
        !email.isEmpty && typedEmail.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(email) == .orderedSame
    }

    public var showsPassword: Bool { !passwordless }

    public var canDelete: Bool {
        emailMatches && (passwordless || !password.isEmpty) && !deleting
    }

    /// Deletes the account; true on success (the session then moves to
    /// the deleted notice).
    @discardableResult
    public func delete() async -> Bool {
        guard canDelete else { return false }
        deleting = true
        error = nil
        offerBrowser = false
        defer { deleting = false }
        // Decided before the deletion: afterwards the device list is gone.
        let macInAccount = await session.isThisMacInAccount()
        do {
            try await session.api.deleteAccount(confirmEmail: typedEmail.trimmingCharacters(in: .whitespaces),
                                                password: passwordless ? "" : password)
        } catch let e as ConsoleError {
            password = ""
            session.handle(e)
            switch e {
            case .rateLimited:
                // 5 password attempts per 15 minutes: show the wait.
                error = session.strings.message(for: e)
            case _ where e.isCredentialsError || e.isSessionEnded:
                // A typo in the password or email, or the session ended:
                // the web console would refuse it the same way.
                error = session.strings.message(for: e)
            case .refused(let text) where text != ConsoleSessionText.unexpected
                && text != ConsoleSessionText.methodUnavailable:
                // The server's own reason (billing unavailable, try again…).
                error = session.strings.message(for: e)
            default:
                // Unknown to this server (an old portal or hub answers with
                // the generic error), an answer this app cannot read, or no
                // connection: the web console's deletion page may work.
                error = session.strings.message(for: e) + "\n" + session.strings("ui.accountDelete.failed")
                offerBrowser = true
            }
            return false
        } catch {
            self.error = session.strings("ui.accountDelete.failed")
            offerBrowser = true
            return false
        }
        await session.accountDeleted(macWasInAccount: macInAccount)
        return true
    }

    public func openInBrowser() {
        session.open(.accountProfile)
    }
}
