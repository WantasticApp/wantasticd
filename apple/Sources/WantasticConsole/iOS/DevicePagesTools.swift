// The device tools on iPhone and iPad (MAC_MAIN_WINDOW.md section 6): the
// remote-access card, Ping (from this iPhone or from the hub) and
// Traceroute (from this iPhone). Every tool says where its packets come
// from; every failure offers Get help.
#if os(iOS)
import Charts
import SwiftUI
import UIKit
import WantasticConsoleAPI
import WantasticDevicePages

/// The Tools tab: the remote-access card and the tool rows.
struct DeviceToolsTabScreen: View {
    let ctx: DeviceContext
    let peer: Peer
    let page: DevicePageModel?
    let actions: DeviceActions

    var body: some View {
        List {
            RemoteAccessSections(ctx: ctx, peer: peer, report: page?.data?.remote, actions: actions, screen: "tools")
            Section(ctx.d("tab.tools")) {
                ToolRows(ctx: ctx, peer: peer, page: page, actions: actions, screen: "tools")
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
        .navigationTitle(ctx.d("tab.tools"))
        .navigationBarTitleDisplayMode(.inline)
        .deviceActions(actions, ctx: ctx, screen: "tools")
    }
}

/// Section 8.3: what the device reports or what the one-shot check found,
/// why something is missing, and Check again (same rules as the first).
struct RemoteAccessSections: View {
    let ctx: DeviceContext
    let peer: Peer
    let report: RemoteAccessReport?
    let actions: DeviceActions
    let screen: String

    var body: some View {
        let d = ctx.d
        let tools = ctx.host.deviceTools
        let check = tools.check(publicKey: peer.publicKey)
        let endpoints = RemoteAccessResolver.endpoints(report: report, check: check)
        let absences = RemoteAccessResolver.absences(report: report, check: check)
        let access = ctx.access(peer)
        let checking = tools.checking.contains(peer.publicKey)
        Section {
            ForEach(endpoints) { e in
                Button {
                    actions.remote(e, peer: peer, ctx: ctx, from: screen)
                } label: {
                    HStack(spacing: WTSpace.m) {
                        WTIconCircle(e.kind.symbol, tint: access == .ok ? .direct : .exitOff)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.remoteTitle(e.kind)).font(WTType.rowTitle).foregroundStyle(.primary)
                            Text([d.ltr("\(e.port)"), e.source == .check ? d("tools.open") : d("common.on"),
                                  e.requiresNLA ? d("tools.nla") : nil].compactMap { $0 }.joined(separator: " · "))
                                .font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                        }
                        Spacer(minLength: WTSpace.s)
                        Text(d("common.open")).font(.subheadline.weight(.semibold))
                    }
                }
                .accessibilityIdentifier("remote-\(e.kind.rawValue)")
            }
            ForEach(Array(absences.enumerated()), id: \.offset) { _, a in
                DeviceNotice(symbol: "info.circle", tint: .exitOff, text: d.absence(a))
            }
            if endpoints.isEmpty && report == nil && check == nil {
                DeviceNotice(symbol: "questionmark.circle", tint: .exitOff, text: d("tools.unknown"))
                if access == .ok {
                    Button {
                        Task { await recheck(access) }
                    } label: {
                        HStack {
                            Text(checking ? d("tools.checking") : d("tools.check"))
                            if checking { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(checking)
                    .accessibilityIdentifier("remoteCheck")
                }
            }
            if let reason = d.reason(access) {
                DeviceNotice(symbol: "exclamationmark.circle", tint: .heroWarn, text: reason)
                if access == .tunnelDown {
                    Button(d("tools.connect")) { Task { await ctx.host.connectTunnel() } }
                }
                WTGetHelpButton(d("common.getHelp"))
            } else if let note = ctx.accountWarning(peer) {
                DeviceNotice(symbol: "info.circle", tint: .exitOff, text: note)
            } else if check != nil && endpoints.isEmpty {
                DeviceNotice(symbol: "exclamationmark.circle", tint: .heroWarn, text: d("tools.mayBlock"))
                WTGetHelpButton(d("common.getHelp"))
            }
        } header: {
            Text(d("tools.remoteAccess"))
        } footer: {
            if report != nil {
                Text(d("tools.reported"))
            } else if let check {
                HStack(spacing: WTSpace.xs) {
                    Text(d("tools.checked", ["age": d.relative(check.checkedAt)]))
                    if access == .ok {
                        Button(d("tools.checkAgain")) { Task { await recheck(access) } }
                            .font(.footnote.weight(.semibold))
                            .disabled(checking)
                            .accessibilityIdentifier("remoteCheckAgain")
                    }
                }
            }
        }
    }

    private func recheck(_ access: DirectAccess) async {
        await ctx.host.deviceTools.runCheck(publicKey: peer.publicKey, address: ctx.address(peer), access: access, force: true)
    }
}

// MARK: - Ping (section 6.1)

struct PingSampleIOS: Identifiable, Equatable {
    let id: Int
    let rtt: Double?
}

struct PingScreen: View {
    let ctx: DeviceContext
    let peer: Peer
    @State private var fromHere = true
    @State private var packets = 4
    @State private var samples: [PingSampleIOS] = []
    @State private var running: Task<Void, Never>?
    @State private var error: String?
    @State private var path: String?
    @State private var chose = false
    @State private var copied = false

    var body: some View {
        let d = ctx.d
        let access = ctx.access(peer)
        let stats = PingStats.from(samples.map(\.rtt))
        List {
            Section {
                Picker(d("action.ping"), selection: $fromHere) {
                    Text(d("ping.fromMac")).tag(true)
                    Text(d("ping.fromHub")).tag(false)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .accessibilityIdentifier("pingVantage")
                .disabled(running != nil)
            } footer: {
                Text(fromHere ? d("ping.footerMac") : d("ping.footerHub"))
            }
            if fromHere, let reason = d.reason(access) {
                Section {
                    DeviceNotice(symbol: "exclamationmark.circle", tint: .heroWarn, text: reason)
                    if access == .tunnelDown {
                        Button(d("tools.connect")) { Task { await ctx.host.connectTunnel() } }
                    }
                    WTGetHelpButton(d("common.getHelp"))
                }
            } else if fromHere, let note = ctx.accountWarning(peer) {
                Section {
                    DeviceNotice(symbol: "info.circle", tint: .exitOff, text: note)
                }
            }
            Section {
                Stepper("\(d("ping.packets")): \(packets)", value: $packets, in: 1...100)
                    .disabled(running != nil)
                Button {
                    if running != nil { stop() } else { start() }
                } label: {
                    HStack(spacing: WTSpace.s) {
                        if running != nil { ProgressView().tint(.white) }
                        Text(running != nil ? d("ping.stop") : d("ping.start"))
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 30)
                }
                .wtProminentButton(tint: running != nil ? WTColor.danger : WTColor.accent)
                .disabled(running == nil && fromHere && access != .ok)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .accessibilityIdentifier("pingStart")
            }
            .listRowSeparator(.hidden)
            if !samples.isEmpty {
                Section {
                    Chart(samples) { s in
                        if let rtt = s.rtt {
                            LineMark(x: .value(d("ping.seq"), s.id), y: .value(d("ping.rtt"), rtt))
                                .foregroundStyle(WTTint.exit.text)
                            PointMark(x: .value(d("ping.seq"), s.id), y: .value(d("ping.rtt"), rtt))
                                .foregroundStyle(WTTint.exit.text)
                        } else {
                            RuleMark(x: .value(d("ping.seq"), s.id)).foregroundStyle(WTColor.danger.opacity(0.4))
                        }
                    }
                    .chartYAxisLabel("ms")
                    .environment(\.layoutDirection, .leftToRight)
                    .frame(height: 150)
                    .accessibilityLabel(d("ping.rtt"))
                    .accessibilityValue(d.ms(stats.avgMs))
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: WTSpace.s), GridItem(.flexible(), spacing: WTSpace.s),
                                        GridItem(.flexible())], spacing: WTSpace.s) {
                        WTMiniTile(value: d.ms(stats.minMs), label: d("ping.min"))
                        WTMiniTile(value: d.ms(stats.avgMs), label: d("ping.avg"))
                        WTMiniTile(value: d.ms(stats.maxMs), label: d("ping.max"))
                        WTMiniTile(value: d.ltr(String(format: "%.0f %%", stats.lossPercent)), label: d("ping.loss"))
                        WTMiniTile(value: d.ms(stats.jitterMs), label: d("ping.jitter"))
                        WTMiniTile(value: "\(stats.received)/\(stats.sent)", label: d("ping.packets"))
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .accessibilityIdentifier("pingTiles")
                } footer: {
                    if let path { Text(d("ping.path", ["path": path])) }
                }
                Section {
                    Button(copied ? d("common.copied") : d("ping.copy")) {
                        UIPasteboard.general.string = resultsText(stats)
                        copied = true
                    }
                }
            }
            if let error {
                Section {
                    DeviceNotice(symbol: "exclamationmark.triangle", tint: .danger, text: d("ping.failed", ["error": error]))
                    WTGetHelpButton(d("common.getHelp"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
        .navigationTitle(d("ping.title", ["device": peer.displayName]))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !chose { fromHere = access == .ok; chose = true }
        }
        .onDisappear { stop() }
        .sensoryFeedback(.success, trigger: running == nil && !samples.isEmpty)
    }

    private func stop() {
        running?.cancel()
        running = nil
    }

    private func start() {
        samples = []
        error = nil
        path = nil
        copied = false
        let count = packets
        let address = ctx.address(peer)
        let host = ctx.host
        let api = host.deviceAPI(for: ctx.session)
        let vantageHere = fromHere
        let peerID = peer.id
        running = Task {
            defer { running = nil }
            if vantageHere {
                // One echo at a time so the chart fills live.
                for i in 1...count {
                    if Task.isCancelled { return }
                    let reply = await host.pingFromHere(ip: address)
                    if Task.isCancelled { return }
                    samples.append(PingSampleIOS(id: i, rtt: reply.rttMs))
                    if let p = reply.path, !p.isEmpty { path = p }
                    if let e = reply.error, !e.isEmpty { error = e }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            } else {
                do {
                    var n = 0
                    for try await event in try await api.hubPing(peerID: peerID, count: count) where !event.isSummary {
                        n += 1
                        samples.append(PingSampleIOS(id: event.sequence > 0 ? event.sequence : n,
                                                     rtt: event.success ? event.rttMs : nil))
                        if !event.error.isEmpty && !event.success { error = event.error }
                    }
                } catch {
                    if !Task.isCancelled { self.error = ctx.session.strings.message(for: error) }
                }
            }
        }
    }

    private func resultsText(_ s: PingStats) -> String {
        let lines = samples.map { "\($0.id): " + ($0.rtt.map { String(format: "%.1f ms", $0) } ?? "timeout") }
        let summary = String(format: "%d sent, %d received, %.0f%% loss", s.sent, s.received, s.lossPercent)
        return (["ping \(peer.displayName) (\(peer.assignedIp))"] + lines + [summary]).joined(separator: "\n")
    }
}

// MARK: - Traceroute (section 6.2)

struct TraceScreen: View {
    let ctx: DeviceContext
    let peer: Peer
    @State private var underlay = false
    @State private var hops: [TraceHop] = []
    @State private var names: [Int: String] = [:]
    @State private var running: Task<Void, Never>?
    @State private var error: String?
    @State private var copied = false

    var body: some View {
        let d = ctx.d
        let access = ctx.access(peer)
        List {
            Section {
                Picker(d("action.trace"), selection: $underlay) {
                    Text(d("trace.overlay")).tag(false)
                    Text(d("trace.underlay")).tag(true)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .disabled(running != nil)
                .accessibilityIdentifier("traceTarget")
            } footer: {
                Text(underlay ? d("trace.underlayFooter") : d("trace.overlayFooter"))
            }
            if !underlay, let reason = d.reason(access) {
                Section {
                    DeviceNotice(symbol: "exclamationmark.circle", tint: .heroWarn, text: reason)
                    if access == .tunnelDown {
                        Button(d("tools.connect")) { Task { await ctx.host.connectTunnel() } }
                    }
                    WTGetHelpButton(d("common.getHelp"))
                }
            }
            Section {
                LabeledContent(d("trace.address"), value: d.ltr(target ?? "—"))
                    .font(.body.monospaced())
                Button {
                    if running != nil { stop() } else { start() }
                } label: {
                    HStack(spacing: WTSpace.s) {
                        if running != nil { ProgressView().tint(.white) }
                        Text(running != nil ? d("ping.stop") : d("ping.start"))
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 30)
                }
                .wtProminentButton(tint: running != nil ? WTColor.danger : WTColor.accent)
                .disabled(running == nil && (target == nil || (!underlay && access != .ok)))
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: WTSpace.s, leading: 0, bottom: 0, trailing: 0))
                .accessibilityIdentifier("traceStart")
            }
            if !hops.isEmpty {
                Section {
                    ForEach(hops) { h in
                        HStack(spacing: WTSpace.m) {
                            Text("\(h.ttl)")
                                .font(.headline.monospacedDigit())
                                .frame(width: 28)
                                .foregroundStyle(h.reachedTarget ? WTTint.direct.text : .primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.ltr(h.address ?? "*")).font(.body.monospaced())
                                Text(d.ltr(h.rttText)).font(WTType.rowDetail).monospacedDigit()
                                    .foregroundStyle(WTColor.textSecondary)
                                if let name = names[h.ttl] {
                                    Text(name).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            if names[h.ttl] == nil, let address = h.address {
                                // Reverse lookup only on a tap, never automatic.
                                Button(d("trace.lookup")) { lookup(h.ttl, address) }
                                    .font(.footnote.weight(.semibold))
                                    .buttonStyle(.borderless)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text(d("trace.hop"))
                }
                Section {
                    Button(copied ? d("common.copied") : d("ping.copy")) {
                        UIPasteboard.general.string = hops.map { "\($0.ttl)  \($0.address ?? "*")  \($0.rttText)" }
                            .joined(separator: "\n")
                        copied = true
                    }
                }
            }
            if let error {
                Section {
                    DeviceNotice(symbol: "exclamationmark.triangle", tint: .danger, text: error)
                    WTGetHelpButton(d("common.getHelp"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .denseList()
        .navigationTitle(d("trace.title", ["device": peer.displayName]))
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { stop() }
    }

    private var target: String? {
        if underlay {
            let host = DeviceHeaderCard.host(of: peer.endpoint)
            return host.isEmpty ? nil : host
        }
        let address = ctx.address(peer)
        return address.isEmpty ? nil : address
    }

    private func stop() {
        running?.cancel()
        running = nil
    }

    private func start() {
        guard let target else {
            error = ctx.d("trace.noEndpoint")
            return
        }
        hops = []
        names = [:]
        error = nil
        copied = false
        let stream = ctx.host.traceroute(to: target)
        running = Task {
            defer { running = nil }
            do {
                for try await hop in stream {
                    hops.append(hop)
                }
            } catch TraceError.unsupportedAddress {
                error = ctx.d("trace.unsupported")
            } catch TraceError.socket(let code) {
                error = ctx.d("trace.unavailable", ["error": "\(code)"])
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func lookup(_ ttl: Int, _ address: String) {
        Task.detached {
            var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_INET, ai_socktype: 0, ai_protocol: 0,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var info: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(address, nil, &hints, &info) == 0, let info else { return }
            defer { freeaddrinfo(info) }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0,
                                 NI_NAMEREQD) == 0
            let name = ok ? String(cString: host) : "—"
            await MainActor.run { names[ttl] = name }
        }
    }
}
#endif
