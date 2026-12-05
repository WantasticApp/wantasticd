#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WantasticAppModel
import WantasticConsole
import WantasticConsoleAPI
import WantasticControl
import WantasticDevicePages
import WantasticKit
import WantasticTerminal
import WantasticTray

public enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general, accounts, console, privacy, diagnostics, about
    public var id: String { rawValue }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .accounts: return "person.2"
        case .console: return "rectangle.3.group"
        case .privacy: return "hand.raised"
        case .diagnostics: return "stethoscope"
        case .about: return "info.circle"
        }
    }
}

/// What Settings needs from the app beyond the window model.
@MainActor
public struct SettingsHooks {
    public var resetVPN: () async -> Void = {}
    public var deleteAccount: () -> Void = {}
    public var firewallStealth: () -> Bool = { false }
    public var coreVersion: () -> String = { "—" }
    public init() {}
}

/// The Settings window (section 4.6): preferences-style tabs, ⌘,.
public struct SettingsView: View {
    let model: MainWindowModel
    let hooks: SettingsHooks
    @Binding var tab: SettingsTab

    public init(model: MainWindowModel, hooks: SettingsHooks, tab: Binding<SettingsTab>) {
        self.model = model
        self.hooks = hooks
        _tab = tab
    }

    public var body: some View {
        let m = model.mac
        TabView(selection: $tab) {
            GeneralSettings(model: model)
                .tabItem { Label(m("settings.general"), systemImage: SettingsTab.general.symbol) }.tag(SettingsTab.general)
            AccountsSettings(model: model)
                .tabItem { Label(m("settings.accounts"), systemImage: SettingsTab.accounts.symbol) }.tag(SettingsTab.accounts)
            ConsoleSettings(model: model, hooks: hooks)
                .tabItem { Label(m("settings.console"), systemImage: SettingsTab.console.symbol) }.tag(SettingsTab.console)
            PrivacySettings(model: model)
                .tabItem { Label(m("settings.privacy"), systemImage: SettingsTab.privacy.symbol) }.tag(SettingsTab.privacy)
            DiagnosticsSettings(model: model, hooks: hooks)
                .tabItem { Label(m("settings.diagnostics"), systemImage: SettingsTab.diagnostics.symbol) }.tag(SettingsTab.diagnostics)
            AboutSettings(model: model, hooks: hooks)
                .tabItem { Label(m("settings.about"), systemImage: SettingsTab.about.symbol) }.tag(SettingsTab.about)
        }
        .frame(width: 560)
        .environment(\.layoutDirection, model.isRightToLeft ? .rightToLeft : .leftToRight)
        .environment(\.consoleStrings, model.consoleStrings)
    }
}

struct GeneralSettings: View {
    let model: MainWindowModel
    @AppStorage("main.showOnLaunch") private var showOnLaunch = true
    @AppStorage("terminal.fontSize") private var fontSize = 13.0
    @AppStorage("terminal.optionAsMeta") private var optionAsMeta = false

    var body: some View {
        let m = model.mac
        Form {
            Toggle(m("settings.showWindow"), isOn: $showOnLaunch)
            Section(m("settings.terminal")) {
                Stepper("\(m("settings.fontSize")): \(Int(fontSize)) pt", value: $fontSize, in: 9...28)
                Toggle(m("settings.optionMeta"), isOn: $optionAsMeta)
            }
            Section(m("settings.language")) {
                Button(m("settings.languageRow")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Text(m("settings.languageFooter")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 300)
    }
}

struct AccountsSettings: View {
    let model: MainWindowModel
    @State private var renaming: Account?
    @State private var newName = ""

    var body: some View {
        let m = model.mac
        let up = model.controller.tunnelStatus.isUp
        Form {
            if !up {
                Text(m("settings.connectToManage")).foregroundStyle(.secondary)
            } else {
                ForEach(model.controller.accounts) { a in
                    HStack {
                        WTInitialsCircle(a.name.isEmpty ? a.id : a.name, size: 28)
                        VStack(alignment: .leading) {
                            Text(a.name.isEmpty ? a.id : a.name)
                            Text(a.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if a.active {
                            WTStatusCapsule(m("settings.active"), tint: .direct)
                        } else {
                            Button(m("settings.use")) { Task { await model.useAccount(a.id) } }
                        }
                        Menu {
                            Button(m("settings.rename")) { newName = a.name; renaming = a }
                            Button(m("settings.remove"), role: .destructive) { Task { await model.removeAccount(a.id) } }
                                .disabled(a.active)
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }
                Button(m("toolbar.addAccount")) { Task { await model.addAccount() } }
            }
            if let error = model.errorMessage {
                HStack {
                    Text(error).foregroundStyle(WTColor.danger)
                    Spacer()
                    WTGetHelpButton(model.strings("help.get"))
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 300)
        .task { await model.refreshAccounts() }
        .sheet(item: $renaming) { a in
            VStack(alignment: .leading, spacing: 12) {
                Text(m("settings.renameTitle")).font(.headline)
                TextField("", text: $newName).textFieldStyle(.roundedBorder).frame(width: 280)
                HStack {
                    Spacer()
                    Button(model.deviceStrings("common.cancel")) { renaming = nil }.keyboardShortcut(.cancelAction)
                    Button(model.consoleStrings("common.save")) {
                        let id = a.id
                        renaming = nil
                        Task { await model.renameAccount(id, to: newName) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
    }
}

struct ConsoleSettings: View {
    let model: MainWindowModel
    let hooks: SettingsHooks

    var body: some View {
        let m = model.mac
        let session = model.consoleSession()
        Form {
            if session.phase == .signedIn {
                Text(m("settings.signedInAs", ["email": session.email.isEmpty ? "—" : session.email]))
                Button(m("settings.signOut")) { Task { await session.signOut() } }
                Section {
                    Button(m("settings.deleteAccount"), role: .destructive) { hooks.deleteAccount() }
                        .foregroundStyle(WTColor.danger)
                        .accessibilityIdentifier("settingsDeleteAccount")
                }
            } else {
                Text(m("settings.consoleSignedOut")).foregroundStyle(.secondary)
                Button(m("devices.signIn")) {
                    model.selection = .overview
                    hooks.deleteAccount()
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 220)
    }
}

struct PrivacySettings: View {
    let model: MainWindowModel
    @State private var version = 0
    @State private var importing = false
    @State private var keyError: String?

    var body: some View {
        let m = model.mac
        let d = model.deviceStrings
        let services = model.terminal
        let _ = version
        Form {
            Button(m("settings.yourData")) { model.hooks.showDeclaration() }
            Button(m("settings.privacyPolicy")) { NSWorkspace.shared.open(ConsoleLink.marked(DataDeclaration.privacyPolicyURL)) }
            Section(m("settings.sshKey")) {
                if let line = SSHKeyManager.publicLine(services.secrets, comment: "wantastic") {
                    Text(line).font(.caption.monospaced()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    HStack {
                        Button(d("term.copyPublicKey")) { copyToPasteboard(line) }
                        Spacer()
                        Button(m("settings.remove"), role: .destructive) {
                            services.secrets.setPrivateKey(nil)
                            version += 1
                        }
                    }
                } else {
                    HStack {
                        Button(d("term.generateKey")) {
                            _ = SSHKeyManager.generate(in: services.secrets)
                            version += 1
                        }
                        Button(d("term.importKey")) { importing = true }
                    }
                }
                if let keyError { Text(keyError).foregroundStyle(WTColor.danger).font(.caption) }
            }
            Section(m("settings.savedPasswords")) {
                let saved = services.secrets.savedPasswords()
                if saved.isEmpty { Text(m("settings.none")).foregroundStyle(.secondary) }
                ForEach(Array(saved.enumerated()), id: \.offset) { _, item in
                    HStack {
                        Text("\(item.user) · \(String(item.deviceID.prefix(16)))").font(.callout.monospaced())
                        Spacer()
                        Button(m("settings.remove")) {
                            services.secrets.setPassword(nil, deviceID: item.deviceID, user: item.user)
                            version += 1
                        }
                    }
                }
            }
            Section(m("settings.knownHosts")) {
                let hosts = services.knownHosts.all
                if hosts.isEmpty { Text(m("settings.none")).foregroundStyle(.secondary) }
                ForEach(hosts) { h in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(h.displayName)
                            Text("\(h.algorithm) \(h.fingerprint)").font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button(m("settings.remove")) {
                            services.knownHosts.remove(host: h.host)
                            version += 1
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 380)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                keyError = d("term.keyInvalid")
                return
            }
            do {
                try SSHKeyManager.importKey(text, into: services.secrets)
                keyError = nil
                version += 1
            } catch SSHKeyError.rsa {
                keyError = d("term.keyRSA")
            } catch SSHKeyError.encrypted {
                keyError = d("term.keyEncrypted")
            } catch {
                keyError = d("term.keyInvalid")
            }
        }
    }
}

struct DiagnosticsSettings: View {
    let model: MainWindowModel
    let hooks: SettingsHooks
    @State private var confirmReset = false
    @State private var copied = false

    var body: some View {
        let m = model.mac
        Form {
            HStack {
                Button(copied ? m("settings.copied") : m("settings.copyDiagnostics")) {
                    Task {
                        model.copy(await text())
                        copied = true
                    }
                }
                Button(m("settings.shareDiagnostics")) {
                    Task {
                        let text = await text()
                        let picker = NSSharingServicePicker(items: [text])
                        if let view = NSApp.keyWindow?.contentView {
                            picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
                        }
                    }
                }
            }
            Text(m("settings.diagnosticsFooter")).font(.footnote).foregroundStyle(.secondary)
            if hooks.firewallStealth() {
                Label(m("settings.firewallStealth"), systemImage: "shield.lefthalf.filled").font(.footnote)
            }
            Section {
                Button(m("settings.resetVPN"), role: .destructive) { confirmReset = true }
                WTGetHelpButton(model.strings("help.get"))
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 260)
        .confirmationDialog(m("settings.resetTitle"), isPresented: $confirmReset) {
            Button(m("settings.reset"), role: .destructive) { Task { await hooks.resetVPN() } }
        } message: {
            Text(m("settings.resetBody"))
        }
    }

    private func text() async -> String {
        let info = Bundle.main.infoDictionary
        return await model.diagnostics(appVersion: info?["CFBundleShortVersionString"] as? String ?? "",
                                       build: info?["CFBundleVersion"] as? String ?? "")
    }
}

struct AboutSettings: View {
    let model: MainWindowModel
    let hooks: SettingsHooks

    var body: some View {
        let m = model.mac
        let info = Bundle.main.infoDictionary
        Form {
            LabeledContent(m("settings.version"),
                           value: "\(info?["CFBundleShortVersionString"] as? String ?? "—") (\(info?["CFBundleVersion"] as? String ?? "—"))")
            LabeledContent(m("settings.core"), value: hooks.coreVersion())
            Section(m("settings.licenses")) {
                Text("SwiftTerm — MIT License").font(.callout)
                Text("swift-nio, swift-nio-ssh, swift-crypto — Apache License 2.0").font(.callout)
            }
            Button(m("settings.source")) {
                NSWorkspace.shared.open(URL(string: "https://github.com/ispapp/wantasticd")!)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 260)
    }
}
#endif
