#if os(macOS)
import Charts
import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticDevicePages
import WantasticKit

// MARK: - Tools tab (section 6)

struct ToolsTab: View {
    let model: MainWindowModel
    let device: Peer
    let report: RemoteAccessReport?
    @Binding var tool: ToolSheet?

    var body: some View {
        let d = model.deviceStrings
        let web = WebPortPicker.choose(ports: device.discoveredPorts, family: device.fingerprint?.osFamily ?? device.deviceFamily)
        let webURL = web.flatMap { LaunchTargets.webURL(address: device.assignedIp, port: $0.port, https: $0.https) }
        VStack(alignment: .leading, spacing: MacScale.sectionGap) {
            RemoteAccessCard(model: model, device: device, report: report)
            MacSection(d("tab.tools")) {
                toolRow(d("tools.ping"), d("tools.pingDetail"), "wave.3.right", .exit, id: "ping") { tool = .ping }
                RowDivider(inset: 48)
                toolRow(d("tools.trace"), d("tools.traceDetail"), "point.topleft.down.to.point.bottomright.curvepath", .relay,
                        id: "trace") { tool = .trace }
                RowDivider(inset: 48)
                toolRow(d("tools.ssh"), d("tools.sshDetail"), "terminal", .direct, id: "ssh-tool") {
                    let port = model.endpoints(publicKey: device.publicKey).first { $0.kind == .ssh }?.port ?? 22
                    let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                                    address: device.assignedIp, online: device.isOnline)
                    if access == .ok {
                        model.openRemote(.ssh, name: device.displayName, publicKey: device.publicKey,
                                         address: device.assignedIp, port: port)
                    } else {
                        model.launcher.explain(access)
                    }
                }
                RowDivider(inset: 48)
                toolRow(d("tools.web"), webURL.map { d("tools.webDetail", ["url": $0.absoluteString]) } ?? d("tools.webConsoleDetail"),
                        "globe", .devices, id: "web") {
                    DeviceActions.openWeb(model: model, device: device)
                }
                if DeviceTabCatalog.isRouterOS(device) {
                    RowDivider(inset: 48)
                    toolRow(d("tools.winbox"), d("tools.winboxDetail", ["address": d.ltr(device.assignedIp)]),
                            "square.grid.3x3", .exitOff, id: "winbox") {
                        model.launcher.winbox(address: device.assignedIp, user: "")
                    }
                }
                RowDivider(inset: 48)
                toolRow(d("tools.webConsole"), d("tools.webConsoleDetail"), "safari", .exitOff, id: "webconsole") {
                    model.consoleSession().open(.device(id: device.id, section: "tools"))
                }
            }
        }
    }

    private func toolRow(_ title: String, _ detail: String, _ symbol: String, _ tint: WTTint, id: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            MacRow(title, detail: detail, symbol: symbol, tint: tint) {
                Image(systemName: "chevron.forward").foregroundStyle(WTColor.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("device-action-\(id)")
    }
}

/// The remote-access card (section 8.3): what the device reports or what
/// the one-shot check found, why something is missing, and Check again.
struct RemoteAccessCard: View {
    let model: MainWindowModel
    let device: Peer
    let report: RemoteAccessReport?
    @State private var checking = false

    var body: some View {
        let d = model.deviceStrings
        let _ = model.checkVersion
        let check = model.checkCache.result(for: device.publicKey)
        let endpoints = RemoteAccessResolver.endpoints(report: report, check: check)
        let absences = RemoteAccessResolver.absences(report: report, check: check)
        let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                        address: device.assignedIp, online: device.isOnline)
        MacSection(d("tools.remoteAccess")) {
            if report != nil {
                Text(d("tools.reported")).font(.caption).foregroundStyle(WTColor.textSecondary)
            } else if let check {
                HStack(spacing: 4) {
                    Text(d("tools.checked", ["age": d.relative(check.checkedAt)]))
                    Button(d("tools.checkAgain")) { Task { await recheck(access) } }
                        .buttonStyle(.link)
                        .disabled(checking || access != .ok)
                }
                .font(.caption)
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                if !endpoints.isEmpty {
                    ForEach(endpoints) { e in
                        HStack(spacing: 10) {
                            WTIconCircle(e.kind.symbol, tint: .direct, size: MacScale.rowIcon)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.remoteTitle(e.kind)).fontWeight(.medium)
                                Text([d.ltr("\(e.port)"), e.source == .check ? d("tools.open") : d("common.on"),
                                      e.requiresNLA ? d("tools.nla") : nil].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(WTColor.textSecondary)
                            }
                            Spacer()
                            RemoteButton(model: model, kind: e.kind, name: device.displayName, publicKey: device.publicKey,
                                         address: device.assignedIp, port: e.port, nla: e.requiresNLA,
                                         online: device.isOnline, compact: false, prominent: e.kind == .ssh)
                        }
                    }
                }
                ForEach(Array(absences.enumerated()), id: \.offset) { _, a in
                    Label(d.absence(a), systemImage: "info.circle")
                        .font(.subheadline).foregroundStyle(WTColor.textSecondary)
                }
                if endpoints.isEmpty && report == nil && check == nil {
                    Text(d("tools.unknown")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if access == .ok {
                        Button {
                            Task { await recheck(access) }
                        } label: {
                            HStack {
                                if checking { ProgressView().controlSize(.small) }
                                Text(checking ? d("tools.checking") : d("tools.check"))
                            }
                        }
                        .wtSecondaryButton()
                        .disabled(checking)
                    }
                }
                if let reason = d.reason(access) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(WTTint.heroWarn.text)
                        Text(reason).font(.subheadline)
                        Spacer()
                        if access == .tunnelDown {
                            Button(d("tools.connect")) { Task { await model.connect() } }.wtSecondaryButton()
                        }
                        WTGetHelpButton(d("common.getHelp"))
                    }
                } else if let note = model.accountWarning(publicKey: device.publicKey, name: device.displayName,
                                                       address: device.assignedIp, online: device.isOnline) {
                    Label(note, systemImage: "info.circle").font(.subheadline).foregroundStyle(WTColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if check != nil && endpoints.isEmpty {
                    HStack {
                        Text(d("tools.mayBlock")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                        Spacer()
                        WTGetHelpButton(d("common.getHelp"))
                    }
                }
            }
            .padding(14)
        }
    }

    private func recheck(_ access: DirectAccess) async {
        checking = true
        defer { checking = false }
        // A manual re-check, same rules: never with the agent's report.
        guard RemoteAccessResolver.mayCheck(report: report, access: access) else { return }
        let result = await ReachabilityCheck.run(host: LaunchTargets.bareAddress(device.assignedIp))
        model.checkCache.store(result, for: device.publicKey)
        model.checkVersionBump()
    }
}

// MARK: - Ping (section 6.1)

struct PingSheet: View {
    let model: MainWindowModel
    let device: Peer
    @Environment(\.dismiss) private var dismiss
    @State private var fromMac = true
    @State private var packets = 10
    @State private var run = PingRun()

    var body: some View {
        let d = model.deviceStrings
        let access = model.directAccess(publicKey: device.publicKey, name: device.displayName,
                                        address: device.assignedIp, online: device.isOnline)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(d("ping.title", ["device": device.displayName])).font(.title3.bold())
                Spacer()
                Button(d("common.done")) { run.stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("", selection: $fromMac) {
                Text(d("ping.fromMac")).tag(true)
                Text(d("ping.fromHub")).tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(fromMac ? d("ping.footerMac") : d("ping.footerHub")).font(.footnote).foregroundStyle(WTColor.textSecondary)
            if fromMac, let reason = d.reason(access) {
                Label(reason, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(WTTint.heroWarn.text)
            } else if fromMac, let note = model.accountWarning(publicKey: device.publicKey, name: device.displayName,
                                                          address: device.assignedIp, online: device.isOnline) {
                Label(note, systemImage: "info.circle").font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ping-account-note")
            }
            HStack {
                Stepper("\(d("ping.packets")): \(packets)", value: $packets, in: 1...100)
                Spacer()
                if run.running {
                    Button(d("ping.stop")) { run.stop() }
                } else {
                    Button(d("ping.start")) {
                        run.start(model: model, address: device.assignedIp, deviceID: device.id, fromMac: fromMac, count: packets)
                    }
                    .wtProminentButton()
                    .disabled(fromMac && access != .ok)
                    .keyboardShortcut(.defaultAction)
                }
            }
            LatencyChart(samples: run.samples, strings: d, height: 170, expected: run.expected)
            PingFigures(strings: d, stats: run.stats)
            if let path = run.path { Text(d("ping.path", ["path": path])).font(.caption).foregroundStyle(WTColor.textSecondary) }
            if let error = run.error {
                InlineError(message: d("ping.failed", ["error": error]), help: d("common.getHelp"))
            }
            HStack {
                Spacer()
                Button(d("ping.copy")) { copyToPasteboard(resultsText(run.stats)) }.disabled(run.samples.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 600, maxWidth: 760)
        .onAppear { fromMac = access == .ok }
        .onDisappear { run.stop() }
    }

    private func resultsText(_ s: PingStats) -> String {
        let lines = run.samples.map { "\($0.id): " + ($0.rtt.map { String(format: "%.1f ms", $0) } ?? "timeout") }
        let summary = String(format: "%d sent, %d received, %.0f%% loss", s.sent, s.received, s.lossPercent)
        return (["ping \(device.displayName) (\(device.assignedIp))"] + lines + [summary]).joined(separator: "\n")
    }
}

// MARK: - Traceroute (section 6.2)

struct TraceSheet: View {
    let model: MainWindowModel
    let device: Peer
    @Environment(\.dismiss) private var dismiss
    @State private var underlay = false
    @State private var hops: [TraceHop] = []
    @State private var names: [Int: String] = [:]
    @State private var running: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        let d = model.deviceStrings
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(d("trace.title", ["device": device.displayName])).font(.title3.bold())
                Spacer()
                Button(d("common.done")) { running?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("", selection: $underlay) {
                Text(d("trace.overlay")).tag(false)
                Text(d("trace.underlay")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(underlay ? d("trace.underlayFooter") : d("trace.overlayFooter"))
                .font(.footnote).foregroundStyle(WTColor.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                ltrText(target ?? "—").font(.body.monospaced())
                Spacer()
                if running != nil {
                    ProgressView().controlSize(.small)
                    Button(d("ping.stop")) { running?.cancel(); running = nil }
                } else {
                    Button(d("ping.start")) { start() }
                        .wtProminentButton()
                        .disabled(target == nil)
                        .keyboardShortcut(.defaultAction)
                }
            }
            Table(hops) {
                TableColumn(d("trace.hop")) { h in Text("\(h.ttl)").monospacedDigit() }.width(40)
                TableColumn(d("trace.address")) { h in ltrText(h.address ?? "*").font(.body.monospaced()) }
                TableColumn(d("trace.name")) { h in
                    if let name = names[h.ttl] {
                        Text(name).lineLimit(1)
                    } else if let address = h.address {
                        Button(d("trace.lookup")) { lookup(h.ttl, address) }.buttonStyle(.link)
                    } else {
                        Text("—")
                    }
                }
                TableColumn(d("trace.rtt")) { h in ltrText(h.rttText).monospacedDigit() }
            }
            .frame(minHeight: 220)
            if let error {
                HStack {
                    Text(error).foregroundStyle(WTColor.danger)
                    Spacer()
                    WTGetHelpButton(d("common.getHelp"))
                }
            }
            HStack {
                Spacer()
                Button(d("ping.copy")) {
                    copyToPasteboard(hops.map { "\($0.ttl)  \($0.address ?? "*")  \($0.rttText)" }.joined(separator: "\n"))
                }
                .disabled(hops.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 520, idealWidth: 600, maxWidth: 720, minHeight: 440)
    }

    private var target: String? {
        if underlay {
            let host = device.endpoint.split(separator: ":").dropLast().joined(separator: ":")
            return host.isEmpty ? nil : host
        }
        return device.assignedIp.isEmpty ? nil : LaunchTargets.bareAddress(device.assignedIp)
    }

    private func start() {
        guard let target else {
            error = model.deviceStrings("trace.noEndpoint")
            return
        }
        hops = []
        names = [:]
        error = nil
        running = Task {
            defer { running = nil }
            do {
                for try await hop in Traceroute.run(to: target) {
                    hops.append(hop)
                }
            } catch TraceError.unsupportedAddress {
                error = model.deviceStrings("trace.unsupported")
            } catch TraceError.socket(let code) {
                error = model.deviceStrings("trace.unavailable", ["error": "\(code)"])
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Reverse lookup only on click (never automatic).
    private func lookup(_ ttl: Int, _ address: String) {
        Task.detached {
            var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_INET, ai_socktype: 0, ai_protocol: 0,
                                 ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
            var info: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(address, nil, &hints, &info) == 0, let info else { return }
            defer { freeaddrinfo(info) }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD) == 0
            let name = ok ? String(cString: host) : "—"
            await MainActor.run { names[ttl] = name }
        }
    }
}
#endif
