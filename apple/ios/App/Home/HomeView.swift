import SwiftUI
import WantasticAppModel
import WantasticControl

/// Home (ios/APP_PLAN.md section 4.1): connect, status, this device, exit
/// node, local access. One column, limited to a readable width on iPad.
struct HomeView: View {
    @Bindable var model: AppModel

    private var s: IOSStrings { model.strings }

    var body: some View {
        let home = model.home
        List {
            if home.showsAllowBanner, model.controller.tunnelStatus == .invalid {
                Section {
                    HStack {
                        Label(s("home.allowBanner"), systemImage: "exclamationmark.shield")
                        Spacer()
                        Button(s("home.allow")) { Task { await model.connect() } }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            Section {
                ConnectControl(hero: home.hero, strings: s) { Task { await model.toggleTunnel() } }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .padding(.vertical, 8)
            }

            Section(s("home.thisDevice")) {
                CopyableRow(title: s("home.vpnIP"), value: home.vpnIP, display: s.ltr(home.vpnIP), copyTitle: s("common.copy"))
                LabeledContent(s("home.latency"), value: home.latency)
                LabeledContent(s("home.traffic"), value: home.traffic)
            }

            Section {
                NavigationLink {
                    ExitNodePicker(model: model)
                } label: {
                    LabeledContent(s("home.exitNode"), value: home.exitValue)
                }
                .disabled(!home.exitEnabled && model.controller.status?.exitNodeState?.using == nil)
            } footer: {
                Text(home.exitFooter)
            }

            Section {
                PendingToggle(toggle: home.offer, workingLabel: s("common.working")) { on in Task { await model.setExitOffer(on) } }
            } footer: {
                Text(home.offer.footer)
            }

            Section {
                PendingToggle(toggle: home.localAccess, workingLabel: s("common.working")) { on in Task { await model.setLocalAccess(on) } }
            } footer: {
                Text(home.localAccess.footer)
            }
        }
        .frame(maxWidth: 700)
        .frame(maxWidth: .infinity)
        .navigationTitle(s("home.title"))
        .refreshable { await model.controller.refresh() }
        .task(id: model.controller.tunnelStatus.isUp) {
            // The gateway round trip every 5 s while Home shows a connected tunnel.
            while !Task.isCancelled, model.controller.tunnelStatus.isUp {
                await model.probeGateway()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

/// The large circular connect control. Accessibility: a toggle named "VPN"
/// whose value is the status line.
struct ConnectControl: View {
    let hero: HomeHero
    let strings: IOSStrings
    let action: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 120
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = false

    var body: some View {
        VStack(spacing: 14) {
            Button(action: action) {
                ZStack {
                    Circle()
                        .fill(hero.isOn ? AnyShapeStyle(tint) : AnyShapeStyle(.quaternary))
                    Circle()
                        .strokeBorder(tint.opacity(hero.isOn ? 0 : 0.6), lineWidth: 3)
                    if hero.busy {
                        Circle()
                            .trim(from: 0, to: 0.25)
                            .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .padding(-8)
                            // Reduce Motion: a still arc; the status line says
                            // what is happening.
                            .rotationEffect(.degrees(spin && !reduceMotion ? 360 : 0))
                            .animation(reduceMotion ? nil : .linear(duration: 1).repeatForever(autoreverses: false),
                                       value: spin)
                            .onAppear { spin = true }
                            .onDisappear { spin = false }
                    }
                    Image(systemName: "power")
                        .font(.system(size: size * 0.38, weight: .semibold))
                        .foregroundStyle(hero.isOn ? Color.white : tint)
                }
                .frame(width: size, height: size)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!hero.enabled)
            .accessibilityLabel(strings("home.vpn"))
            .accessibilityValue(hero.status)
            .accessibilityHint(hero.actionTitle)
            .accessibilityAddTraits(.isToggle)
            .sensoryFeedback(trigger: hero.state) { old, new in
                switch new {
                case .connected, .exitActive: return .success
                case .noInternet: return .warning
                default: return old == .connected || old == .exitActive ? .impact : nil
                }
            }

            Label {
                Text(hero.status)
                    .font(.headline)
                    .multilineTextAlignment(.center)
            } icon: {
                Image(systemName: hero.symbol).foregroundStyle(tint)
            }
            .accessibilityHidden(true)
            Text(hero.actionTitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private var tint: Color {
        switch hero.tone {
        case .on: return .green
        case .warning: return .orange
        case .progress: return .accentColor
        case .off: return .accentColor
        }
    }
}

/// A switch that shows a spinner while its action runs.
struct PendingToggle: View {
    let toggle: HomeToggle
    /// The spinner's spoken label ("Working…").
    let workingLabel: String
    let set: (Bool) -> Void

    var body: some View {
        HStack {
            Toggle(toggle.title, isOn: Binding(get: { toggle.isOn }, set: { set($0) }))
                .disabled(!toggle.enabled)
            if toggle.pending {
                ProgressView()
                    .padding(.leading, 4)
                    .accessibilityLabel(workingLabel)
            }
        }
    }
}

/// The exit-node picker: "Don't use an exit node", then the candidates.
struct ExitNodePicker: View {
    @Bindable var model: AppModel

    private var s: IOSStrings { model.strings }

    var body: some View {
        let picker = model.exitPicker
        List {
            Section {
                Button {
                    Task { await model.stopUsingExit() }
                } label: {
                    row(title: s("exit.none"), detail: nil, checked: picker.noneChecked, pending: false)
                }
                .disabled(!picker.noneEnabled)
            }
            Section {
                if let message = picker.message, picker.rows.isEmpty {
                    Text(message).foregroundStyle(.secondary)
                }
                ForEach(picker.rows) { item in
                    Button {
                        Task { await model.useExit(ip: item.ip, name: item.name) }
                    } label: {
                        row(title: item.name, detail: item.detail, checked: item.checked, pending: item.pending)
                    }
                    .disabled(!item.enabled)
                }
            } footer: {
                Text(s("home.exitFooter"))
            }
        }
        .navigationTitle(s("exit.title"))
        .refreshable { await model.ping(ip: nil, count: 1) }
        .task { await model.ping(ip: nil, count: 1) }
    }

    private func row(title: String, detail: String?, checked: Bool, pending: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if pending {
                ProgressView()
            } else if checked {
                Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
