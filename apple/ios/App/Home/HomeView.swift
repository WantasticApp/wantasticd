import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticControl

/// Home (ios/APP_PLAN.md section 4.1): connect, status, this device, exit
/// node, local access. One column, limited to a readable width on iPad.
struct HomeView: View {
    @Bindable var model: AppModel
    @Environment(\.designScale) private var scale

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
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 0))
            }

            Section(s("home.thisDevice")) {
                CopyableRow(title: s("home.vpnIP"), value: home.vpnIP, display: s.ltr(home.vpnIP), copyTitle: s("common.copy"))
                    .denseRow()
                CounterRow(title: s("home.latency"), value: home.latency)
                    .denseRow()
                CounterRow(title: s("home.traffic"), value: home.traffic)
                    .denseRow()
            }

            Section {
                NavigationLink {
                    ExitNodePicker(model: model)
                } label: {
                    LabeledContent(s("home.exitNode"), value: home.exitValue)
                }
                .disabled(!home.exitEnabled && model.controller.status?.exitNodeState?.using == nil)
                .accessibilityIdentifier("exitNodeRow")
                .font(.callout)
                .denseRow()
            } footer: {
                Text(home.exitFooter)
            }

            // Local access before the exit-node offer: the offer's footer is
            // the long one (battery, data, memory), so on a small iPhone
            // everything above it fits without scrolling.
            Section {
                PendingToggle(toggle: home.localAccess, workingLabel: s("common.working")) { on in Task { await model.setLocalAccess(on) } }
                    .switchIdentifier("localToggle")
                    .denseRow()
            } footer: {
                Text(home.localAccess.footer)
            }

            Section {
                PendingToggle(toggle: home.offer, workingLabel: s("common.working")) { on in Task { await model.setExitOffer(on) } }
                    .switchIdentifier("offerToggle")
                    .denseRow()
            } footer: {
                Text(home.offer.footer)
            }
        }
        .denseList()
        // The hero needs no gap above it under the title.
        .contentMargins(.top, scale.isCompactHeight ? 0 : 8, for: .scrollContent)
        .frame(maxWidth: 700)
        .frame(maxWidth: .infinity)
        .navigationTitle(s("home.title"))
        .adaptiveTitleDisplay()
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
///
/// Off: an outlined circle. Connecting: it fills with the tint while a
/// short arc circles it. Connected: it settles green with a soft halo and
/// the power glyph bounces once. With Reduce Motion every change is a
/// crossfade: no scale, no spinning arc, no bounce.
struct ConnectControl: View {
    let hero: HomeHero
    let strings: IOSStrings
    let action: () -> Void
    @Environment(\.designScale) private var scale
    @Environment(\.reducedMotion) private var reduced
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var bounce = 0

    /// About a third of the window's width (DesignScale), 120 to 168 points.
    private var size: CGFloat { scale.heroDiameter }

    var body: some View {
        VStack(spacing: scale.heroSpacing) {
            Button(action: action) {
                ZStack {
                    // The halo: only while on, drawn as a plain fill (no blur).
                    Circle()
                        .fill(tint.opacity(hero.isOn ? 0.14 : 0))
                        .padding(-scale.haloWidth)
                    ProgressRing(tint: tint, busy: hero.busy, spins: !reduced)
                        .padding(-scale.haloWidth / 2)
                    Circle()
                        .fill(hero.isOn ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(.quaternary))
                    Circle()
                        .strokeBorder(tint.opacity(hero.isOn ? 0 : 0.6), lineWidth: 3)
                    Image(systemName: "power")
                        .font(.system(size: scale.heroGlyph, weight: .semibold))
                        .foregroundStyle(hero.isOn ? Color.white : tint)
                        .symbolEffect(.bounce, options: .nonRepeating, value: bounce)
                }
                .frame(width: size, height: size)
                .scaleEffect(reduced || hero.isOn ? 1 : 0.94)
                .contentShape(Circle())
                // Room for the halo, which is drawn outside the frame.
                .padding(scale.haloWidth)
            }
            .buttonStyle(PressScale(reduced: reduced))
            .disabled(!hero.enabled)
            .accessibilityIdentifier("connectControl")
            .accessibilityLabel(strings("home.vpn"))
            .accessibilityValue(hero.status)
            .accessibilityHint(hero.actionTitle)
            .accessibilityAddTraits(.isToggle)
            .sensoryFeedback(trigger: hero.state) { old, new in Haptics.hero(from: old, to: new)?.sensory }
            .onChange(of: hero.state) { _, new in
                if !reduced, new == .connected || new == .exitActive { bounce += 1 }
            }

            VStack(spacing: 4) {
                // The glyph beside the status, or above it at accessibility
                // sizes, so a long status never breaks inside a word.
                let status = Text(hero.status)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                let glyph = Image(systemName: hero.symbol)
                    .font(.headline)
                    .foregroundStyle(tint)
                    .contentTransition(reduced ? .opacity : .symbolEffect(.replace))
                if typeSize.isAccessibilitySize {
                    VStack(spacing: 4) { glyph; status }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { glyph; status }
                }
                Text(hero.actionTitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .accessibilityHidden(true)
        }
        .animation(Motion.spring(reduced), value: hero.isOn)
        .animation(Motion.spring(reduced), value: hero.tone)
        .animation(Motion.spring(reduced), value: hero.status)
        .animation(.easeInOut(duration: 0.25), value: hero.busy)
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

/// The ring around the connect control while it works: a faint track and a
/// short arc that circles it (driven by the display's timeline, so it stops
/// exactly when the work does). Without `spins` (Reduce Motion) the arc
/// stands still.
private struct ProgressRing: View {
    let tint: Color
    let busy: Bool
    let spins: Bool

    var body: some View {
        TimelineView(.animation(paused: !busy || !spins)) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1
            ZStack {
                Circle().stroke(tint.opacity(0.15), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: 0.28)
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(spins ? turn * 360 : -90))
            }
        }
        .opacity(busy ? 1 : 0)
        .accessibilityHidden(true)
    }
}

/// A gentle press: the control shrinks a little under the finger (not with
/// Reduce Motion).
private struct PressScale: ButtonStyle {
    let reduced: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduced ? 0.95 : 1)
            .animation(reduced ? nil : .spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// A switch that shows a spinner while its action runs.
struct PendingToggle: View {
    let toggle: HomeToggle
    /// The spinner's spoken label ("Working…").
    let workingLabel: String
    let set: (Bool) -> Void
    var identifier = ""
    @Environment(\.reducedMotion) private var reduced

    var body: some View {
        HStack {
            Toggle(toggle.title, isOn: Binding(get: { toggle.isOn }, set: { set($0) }))
                .font(.subheadline)
                .disabled(!toggle.enabled)
                .accessibilityIdentifier(identifier)
            if toggle.pending {
                ProgressView()
                    .padding(.leading, 4)
                    .accessibilityLabel(workingLabel)
                    .transition(.opacity)
            }
        }
        .animation(Motion.spring(reduced), value: toggle.pending)
    }

    func switchIdentifier(_ id: String) -> PendingToggle {
        var copy = self
        copy.identifier = id
        return copy
    }
}

/// The exit-node picker: "Don't use an exit node", then the candidates.
struct ExitNodePicker: View {
    @Bindable var model: AppModel
    @Environment(\.reducedMotion) private var reduced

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
                .accessibilityIdentifier("exit-none")
                .denseRow()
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
                    .accessibilityIdentifier("exit-" + item.ip)
                    .denseRow()
                }
            } footer: {
                Text(s("home.exitFooter"))
            }
        }
        .denseList()
        .navigationTitle(s("exit.title"))
        .animation(Motion.spring(reduced), value: picker)
        .refreshable { await model.ping(ip: nil, count: 1) }
        .task { await model.ping(ip: nil, count: 1) }
    }

    private func row(title: String, detail: String?, checked: Bool, pending: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout).foregroundStyle(.primary)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.opacity)
                }
            }
            Spacer()
            if pending {
                ProgressView()
                    .transition(.opacity)
            } else if checked {
                Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                    .transition(reduced ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
