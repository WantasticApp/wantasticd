#if os(macOS)
import AppKit
import Observation
import SwiftUI
import WantasticConsole
import WantasticDevicePages
import WantasticKit
import WantasticTerminal

/// The terminal's stores and preferences, shared by every terminal window.
@MainActor
public final class TerminalServices {
    public let knownHosts: KnownHostsStore
    public let secrets: any SSHSecretStore
    public let users: SSHUserMemory

    public init(knownHosts: KnownHostsStore, secrets: any SSHSecretStore, users: SSHUserMemory) {
        self.knownHosts = knownHosts
        self.secrets = secrets
        self.users = users
    }

    /// The real stores: known hosts in the App Group (or Application
    /// Support), secrets in the Keychain.
    public static func live(appGroup: String) -> TerminalServices {
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return TerminalServices(knownHosts: KnownHostsStore(file: base.appendingPathComponent("ssh_known_hosts.json")),
                                secrets: KeychainSSHSecretStore(), users: SSHUserMemory())
    }

    /// In memory only (UI fixtures, tests).
    public static func memory() -> TerminalServices {
        TerminalServices(knownHosts: KnownHostsStore(file: nil), secrets: MemorySSHSecretStore(),
                         users: SSHUserMemory(defaults: nil))
    }

    public static var fontSize: CGFloat {
        get { CGFloat(UserDefaults.standard.object(forKey: "terminal.fontSize") as? Double ?? 13) }
        set { UserDefaults.standard.set(Double(min(28, max(9, newValue))), forKey: "terminal.fontSize") }
    }

    public static var optionAsMeta: Bool {
        get { UserDefaults.standard.bool(forKey: "terminal.optionAsMeta") }
        set { UserDefaults.standard.set(newValue, forKey: "terminal.optionAsMeta") }
    }
}

/// One terminal window's content (section 7.3): the SwiftTerm view, the
/// status bar with Reconnect, and the connect form, host-key and failure
/// overlays. Text is always left to right.
public struct TerminalWindowView: View {
    let session: TerminalSessionModel
    let services: TerminalServices
    let strings: DeviceStrings
    @State private var user: String
    @State private var password = ""
    @State private var useKey: Bool
    @State private var savePassword = false
    @State private var fontSize = TerminalServices.fontSize
    @State private var confirmRemoveKey = false
    @FocusState private var focus: Field?

    enum Field { case user, password }

    public init(session: TerminalSessionModel, services: TerminalServices, strings: DeviceStrings) {
        self.session = session
        self.services = services
        self.strings = strings
        _user = State(initialValue: session.target.user)
        _useKey = State(initialValue: services.secrets.privateKey() != nil)
    }

    public var body: some View {
        let d = strings
        VStack(spacing: 0) {
            ZStack {
                TerminalHostView(model: session, fontSize: fontSize, optionAsMeta: TerminalServices.optionAsMeta)
                    .opacity(session.state == .idle ? 0.15 : 1)
                overlay
            }
            Divider()
            HStack(spacing: 8) {
                Image(systemName: session.isConnected ? "circle.fill" : (session.isBusy ? "circle.lefthalf.filled" : "circle"))
                    .font(.system(size: 8))
                    .foregroundStyle(session.isConnected ? WTTint.direct.text : WTColor.textSecondary)
                Text(session.statusLine).font(.caption).foregroundStyle(WTColor.textSecondary).lineLimit(1)
                    .accessibilityIdentifier("terminal-status")
                Spacer()
                if case .closed = session.state {
                    Button(d("term.reconnect")) { session.reconnect() }.controlSize(.small)
                }
                Menu {
                    Button(d("term.copyCommand")) { copyToPasteboard(session.sshCommand) }
                    Divider()
                    Button(d("term.copyPublicKey")) {
                        if let line = SSHKeyManager.publicLine(services.secrets, comment: "wantastic") { copyToPasteboard(line) }
                    }
                    .disabled(services.secrets.privateKey() == nil)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .environment(\.layoutDirection, .leftToRight)
        .frame(minWidth: 480, minHeight: 300)
        .onReceive(NotificationCenter.default.publisher(for: .wantasticTerminalFont)) { note in
            guard let delta = note.object as? Int else { return }
            fontSize = delta == 0 ? 13 : min(28, max(9, fontSize + CGFloat(delta)))
            TerminalServices.fontSize = fontSize
        }
        .onAppear {
            // A saved user with a saved password or key connects at once.
            if !user.isEmpty, useKey || services.secrets.password(deviceID: session.target.deviceID, user: user) != nil,
               session.state == .idle {
                connect(saved: true)
            } else {
                focus = user.isEmpty ? .user : .password
            }
        }
    }

    @ViewBuilder private var overlay: some View {
        let d = strings
        switch session.state {
        case .idle:
            connectForm
        case .awaitingHostKey(let prompt):
            card {
                Text(d("term.hostKeyTitle")).font(.headline)
                Text(d("term.hostKeyBody", ["target": session.target.title])).font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(prompt.algorithm)  \(prompt.fingerprint)")
                    .font(.body.monospaced()).textSelection(.enabled)
                HStack {
                    Button(d("common.cancel")) { session.answerHostKey(trust: false) }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(d("term.trust")) { session.answerHostKey(trust: true) }
                        .keyboardShortcut(.defaultAction)
                        .wtProminentButton()
                        .accessibilityIdentifier("hostkey-trust")
                }
            }
        case .failed(let error):
            card {
                Label(title(error), systemImage: "exclamationmark.triangle.fill").font(.headline)
                    .foregroundStyle(WTColor.danger)
                Text(session.failureText(error)).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                if case .hostKeyChanged(let saved, let presented) = error {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(d("term.savedKey")): \(saved)").font(.caption.monospaced())
                        Text("\(d("term.newKey")): \(presented)").font(.caption.monospaced())
                    }
                    .textSelection(.enabled)
                }
                HStack {
                    WTGetHelpButton(d("common.getHelp"))
                    Spacer()
                    if case .hostKeyChanged = error {
                        Button(d("term.removeKey"), role: .destructive) { confirmRemoveKey = true }
                    }
                    if error == .unsupportedAlgorithms {
                        Button(d("term.copyCommand")) { copyToPasteboard(session.sshCommand) }
                    }
                    if error == .authenticationFailed {
                        Button(d("term.connect")) { resetToForm() }
                    } else {
                        Button(d("term.reconnect")) { session.reconnect() }.wtProminentButton()
                    }
                }
            }
            .confirmationDialog(d("term.removeKeyConfirm", ["target": session.target.title]), isPresented: $confirmRemoveKey) {
                Button(d("term.removeKey"), role: .destructive) { session.removeSavedHostKey() }
            }
        default:
            EmptyView()
        }
    }

    private func title(_ error: SSHSessionError) -> String {
        switch error {
        case .hostKeyChanged: return strings("term.hostKeyChanged")
        case .authenticationFailed: return strings("term.authFailed")
        case .unsupportedAlgorithms: return strings("term.unsupported")
        default: return strings("term.closed")
        }
    }

    private var connectForm: some View {
        let d = strings
        return card {
            Text(d("term.title")).font(.headline)
            Text("\(session.target.deviceName) · \(session.target.address):\(session.target.port)")
                .font(.subheadline.monospaced()).foregroundStyle(WTColor.textSecondary)
            Form {
                TextField(d("term.user"), text: $user)
                    .focused($focus, equals: .user)
                    .textContentType(.username)
                Picker(d("term.auth"), selection: $useKey) {
                    Text(d("term.password")).tag(false)
                    Text(d("term.key")).tag(true)
                }
                .pickerStyle(.segmented)
                if useKey {
                    if let line = SSHKeyManager.publicLine(services.secrets, comment: "wantastic") {
                        Text(line).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        Button(d("term.copyPublicKey")) { copyToPasteboard(line) }
                        Text(d("term.keyFooter")).font(.caption).foregroundStyle(WTColor.textSecondary)
                    } else {
                        Text(d("term.keyNone")).foregroundStyle(WTColor.textSecondary)
                        Button(d("term.generateKey")) { _ = SSHKeyManager.generate(in: services.secrets) }
                    }
                } else {
                    SecureField(d("term.password"), text: $password)
                        .focused($focus, equals: .password)
                        .onSubmit { connect(saved: false) }
                    Toggle(d("term.savePassword"), isOn: $savePassword)
                }
            }
            .formStyle(.columns)
            HStack {
                WTGetHelpButton(d("common.getHelp"))
                Spacer()
                Button(d("term.connect")) { connect(saved: false) }
                    .keyboardShortcut(.defaultAction)
                    .wtProminentButton()
                    .disabled(user.trimmingCharacters(in: .whitespaces).isEmpty || (useKey && services.secrets.privateKey() == nil))
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(18)
            .frame(maxWidth: 440)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(WTColor.hairline))
            .shadow(radius: 12)
            .padding()
    }

    private func connect(saved: Bool) {
        let name = user.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        services.users.remember(name, for: session.target.deviceID)
        session.setUser(name)
        let pw: String? = useKey ? nil : (saved ? nil : password)
        session.connect(SSHCredentials(password: pw, useKey: useKey, savePassword: savePassword && !useKey))
        password = ""
    }

    private func resetToForm() {
        session.resetToIdle()
        focus = .password
    }
}

extension Notification.Name {
    /// ⌘+ / ⌘− / ⌘0 in a terminal window: `object` is +1, -1 or 0.
    public static let wantasticTerminalFont = Notification.Name("app.wantastic.terminalFont")
}
#endif
