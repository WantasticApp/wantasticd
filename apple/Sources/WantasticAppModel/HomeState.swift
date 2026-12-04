import Foundation
import WantasticControl
import WantasticTray

/// What the app is doing to the tunnel right now (the hero's spinner).
public enum TunnelAction: Equatable, Sendable {
    case none
    case connecting
    case disconnecting
}

/// The big connect control on Home (ios/APP_PLAN.md section 4.1). The
/// status line is the tray's (`trayHeroStatus`), so Mac and iPhone say the
/// same thing; the symbol and the action follow the table in 4.1.
public struct HomeHero: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case connect
        case disconnect
        case signIn
    }

    public enum Tone: Equatable, Sendable {
        case on
        case warning
        case off
        case progress
    }

    public var state: TrayState
    /// SF Symbol shown in the control's badge.
    public var symbol: String
    /// The status line ("Connected", "Connecting…", "Using exit node …").
    public var status: String
    public var tone: Tone
    /// The control is drawn filled (the VPN is up or coming up).
    public var isOn: Bool
    /// An action is running: the animated ring.
    public var busy: Bool
    public var action: Action
    public var actionTitle: String
    public var enabled: Bool
}

/// A switch row (exit-node offer, local access).
public struct HomeToggle: Equatable, Sendable {
    public var title: String
    public var isOn: Bool
    public var enabled: Bool
    public var pending: Bool
    public var footer: String
}

/// Everything Home shows, derived from the core's status (pure, tested on
/// macOS).
public struct HomeViewState: Equatable, Sendable {
    public var hero: HomeHero
    public var vpnIP: String
    public var latency: String
    public var traffic: String
    /// The exit node in use ("None" when there is none).
    public var exitValue: String
    public var exitEnabled: Bool
    public var exitFooter: String
    public var offer: HomeToggle
    public var localAccess: HomeToggle
    /// "Allow the VPN configuration to connect" (the configuration is
    /// missing or was declined).
    public var showsAllowBanner: Bool

    public static func derive(status st: StatusResponse?, latency lat: GatewayLatency, tunnelStatus: TunnelStatus,
                              action: TunnelAction = .none, exitTarget: (name: String, ip: String)? = nil,
                              offerPending: Bool = false, localPending: Bool = false,
                              hasVPNConfiguration: Bool = true, strings s: IOSStrings) -> HomeViewState {
        let tray = s.tray
        let v = deriveTrayView(st, lat, tray)
        let tunnelRunning = tunnelStatus.isUp
        let actionText: String
        switch action {
        case .none: actionText = ""
        case .connecting: actionText = s("home.connecting")
        case .disconnecting: actionText = s("home.disconnecting")
        }
        let (status, _) = trayHeroStatus(v, st, tunnelAction: actionText, exitTarget: exitTarget?.name ?? "",
                                          exitIP: exitTarget?.ip ?? "", tray)
        let systemBusy = tunnelStatus == .connecting || tunnelStatus == .disconnecting
        let busy = action != .none || systemBusy || exitTarget != nil

        var hero: HomeHero
        switch v.state {
        case .connected:
            hero = HomeHero(state: v.state, symbol: "checkmark.circle.fill", status: status, tone: .on, isOn: true,
                            busy: busy, action: .disconnect, actionTitle: s("home.disconnect"), enabled: true)
        case .exitActive:
            hero = HomeHero(state: v.state, symbol: "arrow.up.right.circle.fill", status: status, tone: .on,
                            isOn: true, busy: busy, action: .disconnect, actionTitle: s("home.disconnect"),
                            enabled: true)
        case .noInternet:
            hero = HomeHero(state: v.state, symbol: "exclamationmark.triangle.fill", status: status, tone: .warning,
                            isOn: true, busy: busy, action: .disconnect, actionTitle: s("home.disconnect"),
                            enabled: true)
        case .disconnected, .daemonDown:
            // "Daemon not running" means "extension not running" here: the
            // tunnel is simply off.
            let text = v.state == .daemonDown && actionText.isEmpty ? tray("header.disconnected") : status
            hero = HomeHero(state: v.state, symbol: "power", status: clean(text), tone: .off,
                            isOn: tunnelStatus == .connecting || action == .connecting, busy: busy,
                            action: .connect, actionTitle: s("home.connect"), enabled: true)
        case .notSignedIn:
            hero = HomeHero(state: v.state, symbol: "person.crop.circle.badge.questionmark", status: status,
                            tone: .off, isOn: false, busy: false, action: .signIn, actionTitle: s("signin.browser"),
                            enabled: true)
        }
        if busy && hero.tone != .warning { hero.tone = .progress }
        if action != .none { hero.enabled = false }

        var vpnIP = s("home.none")
        if let ip = st?.ips.first(where: { !$0.isEmpty }), tunnelRunning {
            vpnIP = ip.split(separator: "/").first.map(String.init) ?? ip
        }
        let latencyText: String
        if !tunnelUp(v.state) || !lat.measured {
            latencyText = s("home.none")
        } else if !lat.replied {
            latencyText = s("home.noReply")
        } else {
            latencyText = s.milliseconds(lat.ms)
        }
        let traffic = st.map { s("home.trafficValue", ["rx": s.bytes($0.rxBytes), "tx": s.bytes($0.txBytes)]) }
            ?? s("home.none")

        let exit = deriveExitMenu(st, tunnelRunning: tunnelRunning, tray)
        var exitValue = s("home.exitNone")
        if let target = exitTarget {
            exitValue = target.name
        } else if let u = st?.exitNodeState?.using {
            exitValue = firstNonEmpty(u.hostname, u.ip)
        }
        let exitFooter = exit.useEnabled || !exit.items.isEmpty ? s("home.exitFooter")
            : (tunnelRunning ? clean(exit.useTooltip.isEmpty ? s("home.exitFooter") : exit.useTooltip)
                : s("home.connectFirst"))

        // I-D1: the owner keeps "Allow this device as exit node" on iOS. The
        // footer states the battery, data and memory cost.
        var offerFooter = s("home.offerFooter")
        if !tunnelRunning {
            offerFooter = s("home.connectFirst")
        } else if let es = st?.exitNodeState, !es.offerError.isEmpty {
            offerFooter = exit.offerTooltip
        } else if let es = st?.exitNodeState, !es.supported {
            // Not the core's reason: it is English and technical
            // ("exit-node NAT is unsupported (ios)").
            offerFooter = s("exit.unsupported")
        } else if !exit.offerEnabled {
            offerFooter = exit.offerTooltip
        } else if let es = st?.exitNodeState, es.offering, !es.users.isEmpty {
            offerFooter = exit.offerTooltip + "\n" + s("home.offerFooter")
        }
        let offer = HomeToggle(title: s("home.offer"), isOn: exit.offerChecked,
                               enabled: exit.offerEnabled && tunnelRunning && !offerPending,
                               pending: offerPending, footer: offerFooter)

        let local = deriveLocalAccess(st, on: st?.localAccess ?? false, pending: "", tunnelRunning: tunnelRunning, tray)
        let localFooter = tunnelRunning ? (local.enabled ? s("home.localFooter") : local.tooltip) : s("home.connectFirst")
        let localAccess = HomeToggle(title: s("home.local"), isOn: local.checked,
                                     enabled: local.enabled && !localPending, pending: localPending,
                                     footer: localFooter)

        return HomeViewState(hero: hero, vpnIP: vpnIP, latency: latencyText, traffic: traffic, exitValue: exitValue,
                             exitEnabled: exit.useEnabled && tunnelRunning, exitFooter: exitFooter, offer: offer,
                             localAccess: localAccess, showsAllowBanner: !hasVPNConfiguration)
    }

    /// The tray's menu text without its leading state dot.
    static func clean(_ text: String) -> String {
        String(text.drop(while: { "●○ ".contains($0) }))
    }
}

/// The gateway probe's bookkeeping (the tray's `pingAll`): a reply resets
/// the miss streak, a miss within `missTTL` of the last probe extends it.
public enum GatewayProbe {
    public static let missTTL: TimeInterval = 30

    public static func update(_ last: GatewayLatency, lastAt: Date?, reply: PingResponse?, now: Date = Date())
        -> GatewayLatency {
        // Only a probe the core sent counts; a refused ping leaves the last value.
        guard let reply, reply.error.isEmpty else { return last }
        var l = GatewayLatency(measured: true)
        if let r = reply.results.first, r.received > 0 {
            (l.replied, l.ms) = (true, r.avgMs)
        } else {
            l.misses = 1
            if let lastAt, now.timeIntervalSince(lastAt) <= missTTL { l.misses += last.misses }
        }
        return l
    }
}
