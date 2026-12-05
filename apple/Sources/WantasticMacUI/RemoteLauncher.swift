#if os(macOS)
import AppKit
import Observation
import SwiftUI
import WantasticConsole
import WantasticDevicePages
import WantasticKit
import WantasticTerminal

/// Opens the direct tools (MAC_MAIN_WINDOW.md sections 6.4–6.7): Screen
/// Sharing (`vnc://`), Remote Desktop (a `.rdp` file in Microsoft's Windows
/// App), WinBox and the device's web page. Wantastic never handles those
/// passwords. A missing app or a refused open is explained with Get help.
@MainActor
@Observable
public final class RemoteLauncher {
    public struct Alert: Identifiable {
        public enum Action { case getWindowsApp, getWinbox, copy(String), connect, help }
        public let id = UUID()
        public var title: String
        public var message: String
        public var actions: [(String, Action)]
    }

    public var alert: Alert?
    @ObservationIgnored let strings: DeviceStrings

    init(strings: DeviceStrings) {
        self.strings = strings
    }

    public func vnc(address: String, port: Int) {
        guard let url = LaunchTargets.vncURL(address: address, port: port) else { return }
        open(url, target: strings("tools.vnc"))
    }

    public func rdp(deviceName: String, address: String, port: Int, nla: Bool) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: LaunchTargets.windowsAppBundleID) else {
            alert = Alert(title: strings("rdp.missing"), message: strings("rdp.missingBody"),
                          actions: [(strings("rdp.get"), .getWindowsApp),
                                    (strings("winbox.copy"), .copy("\(LaunchTargets.bareAddress(address)):\(port)"))])
            return
        }
        do {
            let file = try RDPFile.write(deviceName: deviceName, address: address, port: port, nla: nla)
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error {
                    Task { @MainActor in self.failed(self.strings("tools.rdp"), error) }
                }
            }
        } catch {
            alert = Alert(title: strings("tools.rdp"), message: strings("rdp.failed", ["error": error.localizedDescription]),
                          actions: [])
        }
    }

    public func winbox(address: String, user: String) {
        let app = LaunchTargets.winboxBundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
            ?? LaunchTargets.winboxAppNames.lazy.map { URL(fileURLWithPath: "/Applications/" + $0) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        let target = LaunchTargets.winboxArguments(address: address, user: "").first ?? address
        guard let app else {
            alert = Alert(title: strings("winbox.missing"), message: strings("winbox.missingBody"),
                          actions: [(strings("winbox.get"), .getWinbox), (strings("winbox.copy"), .copy(target))])
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = LaunchTargets.winboxArguments(address: address, user: user)
        NSWorkspace.shared.openApplication(at: app, configuration: config) { _, error in
            if let error {
                Task { @MainActor in self.failed(self.strings("tools.winbox"), error) }
            }
        }
    }

    public func web(_ url: URL) {
        open(url, target: url.absoluteString)
    }

    /// Explains why a direct tool cannot run (section 8.5), with Get help
    /// (and Connect when the tunnel is down).
    public func explain(_ access: DirectAccess) {
        guard let reason = strings.reason(access) else { return }
        alert = Alert(title: reason, message: "",
                      actions: access == .tunnelDown ? [(strings("tools.connect"), .connect)] : [])
    }

    private func open(_ url: URL, target: String) {
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                Task { @MainActor in self.failed(target, error) }
            }
        }
    }

    private func failed(_ target: String, _ error: Error) {
        alert = Alert(title: strings("launch.failed", ["target": target]), message: error.localizedDescription,
                      actions: [])
    }
}

/// One remote-access button (SSH / Screen Share / Remote Desktop), on rows,
/// headers and inspectors. Dimmed with the reason when this Mac cannot
/// reach the device; a click then explains it (section 8.5).
struct RemoteButton: View {
    let model: MainWindowModel
    let kind: RemoteKind
    let name: String
    let publicKey: String
    let address: String
    let port: Int
    var nla = false
    let online: Bool
    /// Icon only (rows); else icon and title (headers).
    var compact = true
    var prominent = false

    var body: some View {
        let access = model.directAccess(publicKey: publicKey, name: name, address: address, online: online)
        let label = model.deviceStrings.remoteTo(kind, device: name)
        let reason = model.deviceStrings.reason(access)
        Group {
            if compact {
                Button(action: { run(access) }) {
                    Image(systemName: kind.symbol)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            } else if prominent {
                Button(action: { run(access) }) {
                    Label(model.deviceStrings.remoteTitle(kind), systemImage: kind.symbol)
                }
                .wtProminentButton()
            } else {
                Button(action: { run(access) }) {
                    Label(model.deviceStrings.remoteTitle(kind), systemImage: kind.symbol)
                }
                .wtSecondaryButton()
            }
        }
        .opacity(access == .ok ? 1 : 0.45)
        .help(reason ?? label)
        .accessibilityLabel(label)
        .accessibilityHint(reason ?? "")
        .accessibilityIdentifier("device-action-\(kind.actionID)")
    }

    private func run(_ access: DirectAccess) {
        guard access == .ok else {
            model.launcher.explain(access)
            return
        }
        model.openRemote(kind, name: name, publicKey: publicKey, address: address, port: port, nla: nla)
    }
}

extension MainWindowModel {
    /// Opens one remote-access kind for a device.
    public func openRemote(_ kind: RemoteKind, name: String, publicKey: String, address: String, port: Int,
                           nla: Bool = false) {
        switch kind {
        case .ssh:
            let deviceID = publicKey.isEmpty ? address : publicKey
            let user = terminal.users.user(for: deviceID) ?? ""
            hooks.openTerminal(SSHTarget(deviceID: deviceID, deviceName: name, address: address, port: port, user: user), nil)
        case .vnc:
            launcher.vnc(address: address, port: port)
        case .rdp:
            launcher.rdp(deviceName: name, address: address, port: port, nla: nla)
        }
    }
}

/// The launcher's alert, with its actions and Get help.
struct LauncherAlertModifier: ViewModifier {
    let model: MainWindowModel

    func body(content: Content) -> some View {
        let launcher = model.launcher
        content.alert(launcher.alert?.title ?? "", isPresented: Binding(get: { launcher.alert != nil },
                                                                     set: { if !$0 { launcher.alert = nil } }),
                      presenting: launcher.alert) { alert in
            ForEach(Array(alert.actions.enumerated()), id: \.offset) { _, action in
                Button(action.0) { perform(action.1) }
            }
            Button(model.deviceStrings("common.getHelp")) { NSWorkspace.shared.open(WTHelp.docsURL) }
            Button(model.deviceStrings("common.close"), role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
    }

    private func perform(_ action: RemoteLauncher.Alert.Action) {
        switch action {
        case .getWindowsApp: NSWorkspace.shared.open(LaunchTargets.windowsAppStoreURL)
        case .getWinbox: NSWorkspace.shared.open(LaunchTargets.winboxDownloadURL)
        case .copy(let text): copyToPasteboard(text)
        case .connect: Task { await model.connect() }
        case .help: NSWorkspace.shared.open(WTHelp.docsURL)
        }
    }
}
#endif
