// The native SSH terminal on iPhone and iPad (MAC_MAIN_WINDOW.md section
// 7.4): a connect form, then a full-screen SwiftTerm view with the accessory
// key row. Host keys are trusted on first use and blocked when they change;
// passwords and the key live only in the Keychain. One session at a time;
// leaving the app ends it (iOS suspends the socket), with Reconnect.
#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WantasticDevicePages
import WantasticTerminal

/// User, port and how to sign in.
struct SSHConnectSheet: View {
    let ctx: DeviceContext
    let request: DeviceActions.SSHRequest
    let connect: (DeviceActions.SSHRequest, SSHCredentials) -> Void
    @State private var user: String
    @State private var port: String
    @State private var useKey: Bool
    @State private var password = ""
    @State private var savePassword = false
    @State private var keyError: String?
    @State private var importing = false
    @State private var copied = false
    @State private var hasKey: Bool
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?

    enum Field { case user, password }

    init(ctx: DeviceContext, request: DeviceActions.SSHRequest,
         connect: @escaping (DeviceActions.SSHRequest, SSHCredentials) -> Void) {
        self.ctx = ctx
        self.request = request
        self.connect = connect
        _user = State(initialValue: request.target.user)
        _port = State(initialValue: "\(request.target.port)")
        let hasKey = ctx.host.sshSecrets.privateKey() != nil
        _hasKey = State(initialValue: hasKey)
        _useKey = State(initialValue: hasKey)
    }

    private var savedPassword: Bool {
        !user.isEmpty && ctx.host.sshSecrets.password(deviceID: request.target.deviceID, user: user) != nil
    }

    private var canConnect: Bool {
        guard !user.trimmingCharacters(in: .whitespaces).isEmpty, let p = Int(port), (1...65_535).contains(p) else { return false }
        return useKey ? hasKey : (!password.isEmpty || savedPassword)
    }

    var body: some View {
        let d = ctx.d
        NavigationStack {
            Form {
                Section {
                    LabeledContent(d("term.device"), value: request.target.deviceName)
                    LabeledContent(d("trace.address"), value: d.ltr(request.target.address))
                        .font(.body.monospaced())
                    TextField(d("term.user"), text: $user)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                        .focused($focus, equals: .user)
                        .accessibilityIdentifier("sshUser")
                    TextField(d("term.port"), text: $port)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("sshPort")
                }
                Section {
                    Picker(d("term.auth"), selection: $useKey) {
                        Text(d("term.password")).tag(false)
                        Text(d("term.key")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sshAuth")
                    if useKey {
                        keyRows(d)
                    } else {
                        SecureField(savedPassword ? "••••••••" : d("term.password"), text: $password)
                            .textContentType(.password)
                            .focused($focus, equals: .password)
                            .accessibilityIdentifier("sshPassword")
                        Toggle(d("term.savePassword"), isOn: $savePassword)
                    }
                } footer: {
                    if useKey { Text(d("term.keyFooter")) }
                }
                if let keyError {
                    Section {
                        DeviceNotice(symbol: "exclamationmark.triangle", tint: .danger, text: keyError)
                        WTGetHelpButton(d("common.getHelp"))
                    }
                }
            }
            .navigationTitle(d("term.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(d("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(d("term.connect")) { submit() }
                        .disabled(!canConnect)
                        .accessibilityIdentifier("sshConnect")
                }
            }
            .onAppear { focus = user.isEmpty ? .user : (useKey ? nil : .password) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text, .item]) { result in
                importKey(result)
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private func keyRows(_ d: DeviceStrings) -> some View {
        let secrets = ctx.host.sshSecrets
        if hasKey, let line = SSHKeyManager.publicLine(secrets, comment: "wantastic") {
            Text(d.ltr(line)).font(.caption.monospaced()).lineLimit(3).truncationMode(.middle)
                .textSelection(.enabled)
            Button(copied ? d("common.copied") : d("term.copyPublicKey")) {
                UIPasteboard.general.string = line
                copied = true
            }
        } else {
            Text(d("term.keyNone")).foregroundStyle(WTColor.textSecondary)
            Button(d("term.generateKey")) {
                _ = SSHKeyManager.generate(in: secrets)
                hasKey = true
            }
            .accessibilityIdentifier("sshGenerateKey")
        }
        Button(d("term.importKey")) { importing = true }
    }

    private func importKey(_ result: Result<URL, Error>) {
        let d = ctx.d
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            keyError = d("term.keyInvalid")
            return
        }
        do {
            try SSHKeyManager.importKey(text, into: ctx.host.sshSecrets)
            hasKey = true
            keyError = nil
        } catch SSHKeyError.rsa {
            keyError = d("term.keyRSA")
        } catch SSHKeyError.encrypted {
            keyError = d("term.keyEncrypted")
        } catch {
            keyError = d("term.keyInvalid")
        }
    }

    private func submit() {
        guard canConnect else { return }
        var target = request.target
        target.user = user.trimmingCharacters(in: .whitespaces)
        target.port = Int(port) ?? 22
        var request = self.request
        request.target = target
        let credentials = SSHCredentials(password: useKey || password.isEmpty ? nil : password, useKey: useKey,
                                         savePassword: savePassword && !useKey && !password.isEmpty)
        connect(request, credentials)
    }
}

/// The full-screen terminal.
struct TerminalScreen: View {
    let ctx: DeviceContext
    @Bindable var model: TerminalSessionModel
    let close: () -> Void
    @AppStorage("terminal.fontSize") private var fontSize: Double = UIDevice.current.userInterfaceIdiom == .pad ? 13 : 11
    @State private var askClose = false
    @State private var pasteRequest: PasteRequest?
    @State private var confirmRemoveKey = false
    @Environment(\.scenePhase) private var scenePhase

    struct PasteRequest: Identifiable {
        let id = UUID()
        let lines: Int
        let paste: () -> Void
    }

    var body: some View {
        let d = ctx.d
        NavigationStack {
            VStack(spacing: 0) {
                TerminalHostView(model: model, fontSize: CGFloat(fontSize), strings: d,
                                 confirmPaste: { lines, paste in pasteRequest = PasteRequest(lines: lines, paste: paste) },
                                 changeFont: { step in fontSize = TerminalKeys.fontSize(fontSize, step: step) })
                    .environment(\.layoutDirection, .leftToRight)
                    .overlay { stateOverlay(d) }
                statusBar(d)
            }
            .background(Color(.systemBackground))
            .navigationTitle(model.target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(d("common.done")) {
                        if model.isConnected { askClose = true } else { finish() }
                    }
                    .accessibilityIdentifier("terminalDone")
                }
                ToolbarItem(placement: .primaryAction) { keysMenu(d) }
            }
            .confirmationDialog(d("term.closeTitle"), isPresented: $askClose, titleVisibility: .visible) {
                Button(d("term.closeConfirm"), role: .destructive) { finish() }
                Button(d("common.cancel"), role: .cancel) {}
            } message: {
                Text(d("term.closeBody", ["target": model.target.title]))
            }
            .confirmationDialog(d("term.pasteTitle", ["count": "\(pasteRequest?.lines ?? 0)"]),
                                isPresented: Binding(get: { pasteRequest != nil }, set: { if !$0 { pasteRequest = nil } }),
                                titleVisibility: .visible, presenting: pasteRequest) { request in
                Button(d("term.paste")) { request.paste() }
                Button(d("common.cancel"), role: .cancel) {}
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.appMovedToBackground() }
        }
        .onChange(of: ctx.host.tunnelIsUp) { _, up in
            if !up { model.vpnDisconnected() }
        }
        .interactiveDismissDisabled()
    }

    private func finish() {
        model.close()
        close()
    }

    private func keysMenu(_ d: DeviceStrings) -> some View {
        Menu {
            Button(d("term.paste"), systemImage: "doc.on.clipboard") {
                let text = UIPasteboard.general.string ?? ""
                guard !text.isEmpty else { return }
                if let lines = TerminalKeys.pasteNeedsConfirmation(text) {
                    pasteRequest = PasteRequest(lines: lines) { model.send(Array(text.utf8)) }
                } else {
                    model.send(Array(text.utf8))
                }
            }
            .disabled(!model.isConnected)
            Button(d("term.clear"), systemImage: "clear") {
                // Through the view: ⌘K's own action.
                UIApplication.shared.sendAction(Selector(("clearCommand")), to: nil, from: nil, for: nil)
            }
            Divider()
            Button(d("term.bigger"), systemImage: "textformat.size.larger") { fontSize = TerminalKeys.fontSize(fontSize, step: 1) }
            Button(d("term.smaller"), systemImage: "textformat.size.smaller") { fontSize = TerminalKeys.fontSize(fontSize, step: -1) }
            Button(d("term.defaultSize"), systemImage: "textformat.size") { fontSize = TerminalKeys.fontSize(fontSize, step: 0) }
            Divider()
            Button(d("term.copyCommand"), systemImage: "doc.on.doc") { UIPasteboard.general.string = model.sshCommand }
            if !model.isConnected && !model.isBusy {
                Button(d("term.reconnect"), systemImage: "arrow.clockwise") { model.reconnect() }
            }
        } label: {
            Label(d("term.keys"), systemImage: "keyboard")
        }
        .accessibilityIdentifier("terminalKeys")
    }

    private func statusBar(_ d: DeviceStrings) -> some View {
        HStack(spacing: WTSpace.s) {
            Image(systemName: model.isConnected ? "circle.fill" : "circle")
                .imageScale(.small)
                .foregroundStyle(model.isConnected ? WTTint.direct.text : WTColor.textSecondary)
            Text(d.ltr(model.statusLine))
                .font(.caption.monospacedDigit())
                .foregroundStyle(WTColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: WTSpace.s)
            if model.state == .closed || isFailed {
                Button(d("term.reconnect")) { model.reconnect() }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("terminalReconnect")
            }
        }
        .padding(.horizontal, WTSpace.m)
        .padding(.vertical, WTSpace.s)
        .background(.bar)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminalStatus")
    }

    private var isFailed: Bool {
        if case .failed = model.state { return true }
        return false
    }

    /// The host key question, a failure, or the background notice: a card
    /// over the terminal (the terminal itself stays as it was).
    @ViewBuilder private func stateOverlay(_ d: DeviceStrings) -> some View {
        switch model.state {
        case .awaitingHostKey(let prompt):
            card {
                Label(d("term.hostKeyTitle"), systemImage: "lock.shield").font(.headline)
                Text(d("term.hostKeyBody", ["target": model.target.title])).font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(d.ltr("\(prompt.algorithm) \(prompt.fingerprint)"))
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .accessibilityIdentifier("hostKeyFingerprint")
                HStack {
                    Button(d("common.cancel")) { model.answerHostKey(trust: false) }
                        .wtSecondaryButton()
                    Spacer()
                    Button(d("term.trust")) { model.answerHostKey(trust: true) }
                        .wtProminentButton(tint: WTColor.accent)
                        .accessibilityIdentifier("hostKeyTrust")
                }
            }
        case .failed(let error):
            card {
                if case .hostKeyChanged(let saved, let presented) = error {
                    Label(d("term.hostKeyChanged"), systemImage: "exclamationmark.shield.fill")
                        .font(.headline).foregroundStyle(WTColor.danger)
                    Text(model.failureText(error)).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    Text(d.ltr("\(d("term.savedKey")): \(saved)\n\(d("term.newKey")): \(presented)"))
                        .font(.caption.monospaced())
                    Button(d("term.removeKey"), role: .destructive) { confirmRemoveKey = true }
                        .confirmationDialog(d("term.removeKeyConfirm", ["target": model.target.title]),
                                            isPresented: $confirmRemoveKey, titleVisibility: .visible) {
                            Button(d("term.removeKey"), role: .destructive) { model.removeSavedHostKey() }
                            Button(d("common.cancel"), role: .cancel) {}
                        }
                } else {
                    Label(model.failureText(error), systemImage: "exclamationmark.triangle")
                        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    WTGetHelpButton(d("common.getHelp"))
                    Spacer()
                    Button(d("term.copyCommand")) { UIPasteboard.general.string = model.sshCommand }
                        .wtSecondaryButton()
                    Button(d("term.reconnect")) { model.reconnect() }
                        .wtProminentButton(tint: WTColor.accent)
                }
            }
        case .closed where model.endedInBackground:
            card {
                Label(d("term.backgroundEnded"), systemImage: "moon.zzz").font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(d("term.reconnect")) { model.reconnect() }
                        .wtProminentButton(tint: WTColor.accent)
                }
            }
        default:
            EmptyView()
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: WTSpace.m) { content() }
            .padding(WTSpace.l)
            .frame(maxWidth: 520)
            .wtGlass(RoundedRectangle(cornerRadius: WTRadius.card, style: .continuous))
            .padding(WTSpace.l)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .environment(\.layoutDirection, ctx.d.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}
#endif
