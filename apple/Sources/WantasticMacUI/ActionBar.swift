#if os(macOS)
import SwiftUI
import WantasticConsole
import WantasticDevicePages
import WantasticKit

/// The action bar under a device or peer title: every remote-access kind in
/// a fixed order (SSH, Screen Share, Remote Desktop), then Web page, Winbox
/// and Ping, one size and style. The first detected remote kind is the one
/// prominent action; kinds the device does not report stay visible, dimmed,
/// with "Not detected" (they still explain themselves on click).
struct ActionBar: View {
    let model: MainWindowModel
    let name: String
    let publicKey: String
    let address: String
    let online: Bool
    var web: (() -> Void)?
    var winbox: (() -> Void)?
    var ping: (() -> Void)?
    var pinging = false
    /// Titles beside the icons; nil picks what fits. Narrow columns whose
    /// width follows their content (the inspector) pass false: a choice
    /// that changes the width it is measured in never settles.
    var titles: Bool?

    var body: some View {
        let endpoints = model.endpoints(publicKey: publicKey)
        let primary = RemoteKind.allCases.first { k in endpoints.contains { $0.kind == k } }
        if let titles {
            row(endpoints, primary: primary, titles: titles)
        } else {
            ViewThatFits(in: .horizontal) {
                row(endpoints, primary: primary, titles: true)
                row(endpoints, primary: primary, titles: false)
            }
        }
    }

    private func row(_ endpoints: [RemoteEndpoint], primary: RemoteKind?, titles: Bool) -> some View {
        let d = model.deviceStrings
        return HStack(spacing: 8) {
            ForEach(RemoteKind.allCases) { kind in
                let endpoint = endpoints.first { $0.kind == kind }
                remote(kind, endpoint: endpoint, prominent: kind == primary, titles: titles)
            }
            if let web {
                action(d("action.web"), "globe", titles: titles, id: "web", action: web)
            }
            if let winbox {
                action(d("action.winbox"), "square.grid.3x3", titles: titles, id: "winbox", action: winbox)
            }
            if let ping {
                Button(action: ping) {
                    HStack(spacing: 5) {
                        if pinging {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "wave.3.right")
                        }
                        if titles { Text(d("action.ping")) }
                    }
                }
                .buttonStyle(.bordered)
                .help(d("action.ping"))
                .accessibilityLabel(d("action.ping"))
                .accessibilityIdentifier("device-action-ping")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func remote(_ kind: RemoteKind, endpoint: RemoteEndpoint?, prominent: Bool, titles: Bool) -> some View {
        let d = model.deviceStrings
        let access = model.directAccess(publicKey: publicKey, name: name, address: address, online: online)
        let title = d.remoteTitle(kind)
        let detected = endpoint != nil
        let reason: String? = detected ? d.reason(access) : model.mac("action.notDetected", ["kind": title])
        let button = Button {
            guard let endpoint else { return }
            if access == .ok {
                model.openRemote(kind, name: name, publicKey: publicKey, address: address, port: endpoint.port,
                                 nla: endpoint.requiresNLA)
            } else {
                model.launcher.explain(access)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: kind.symbol)
                if titles { Text(title) }
            }
        }
        .disabled(!detected)
        .opacity(detected && access != .ok ? 0.6 : 1)
        .help(reason ?? d.remoteTo(kind, device: name))
        .accessibilityLabel(title)
        .accessibilityHint(reason ?? "")
        .accessibilityIdentifier("device-action-\(kind.actionID)")
        if prominent && detected {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func action(_ title: String, _ symbol: String, titles: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                if titles { Text(title) }
            }
        }
        .buttonStyle(.bordered)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("device-action-\(id)")
    }
}
#endif
