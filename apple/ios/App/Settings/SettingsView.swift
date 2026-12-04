import SwiftUI
import UIKit
import WantasticAppModel
import WantasticConsole
import WantasticControl
import WantasticKit
import WantasticTray

/// Settings (ios/APP_PLAN.md section 4.4): accounts, console and account
/// deletion, privacy, diagnostics, language, about.
struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var renaming: Account?
    @State private var newName = ""
    @State private var removing: Account?
    @State private var showDeclaration = false
    @State private var safari: IdentifiedURL?
    @State private var confirmReset = false
    @State private var diagnostics: String?
    @State private var buildingDiagnostics = false
    @State private var memory: HostMemory?
    @State private var coreVersion = "—"

    private var s: IOSStrings { model.strings }

    var body: some View {
        Form {
            accounts
            consoleSection
            Section(s("settings.privacy")) {
                Group {
                    Button(s("settings.declaration")) { showDeclaration = true }
                    Button(s("settings.privacyPolicy")) { safari = IdentifiedURL(url: ConsoleLink.marked(DataDeclaration.privacyPolicyURL)) }
                    Button(s("settings.terms")) { safari = IdentifiedURL(url: ConsoleLink.marked(DataDeclaration.termsURL)) }
                }
                .settingsRow()
            }
            diagnosticsSection
            Section(s("settings.language")) {
                Button(s("settings.languageChange")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .settingsRow()
            }
            about
        }
        .denseList()
        .navigationTitle(s("settings.title"))
        .adaptiveTitleDisplay()
        .accessibilityIdentifier("settingsList")
        .task {
            await model.refreshAccounts()
            memory = await model.extensionMemory()
            coreVersion = await Task.detached { AppModel.coreVersion() }.value
        }
        .refreshable {
            await model.refreshAccounts()
            memory = await model.extensionMemory()
        }
        .sheet(isPresented: $showDeclaration) { DeclarationView(strings: s, mode: .review) }
        .sheet(item: $safari) { item in SafariView(url: item.url).ignoresSafeArea() }
        .alert(s("settings.renameTitle"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(s("settings.accountName"), text: $newName)
            Button(s("common.cancel"), role: .cancel) {}
            Button(s("common.save")) {
                if let account = renaming { Task { await model.renameAccount(account.id, to: newName) } }
            }
        }
        .confirmationDialog(s("settings.removeTitle", ["name": removing?.name ?? ""]),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button(s("settings.remove"), role: .destructive) {
                if let account = removing { Task { await model.removeAccount(account.id) } }
            }
            Button(s("common.cancel"), role: .cancel) {}
        } message: {
            Text(s("settings.removeBody"))
        }
        .confirmationDialog(s("settings.resetTitle"), isPresented: $confirmReset, titleVisibility: .visible) {
            Button(s("settings.resetConfirm"), role: .destructive) { Task { await model.resetVPNConfiguration() } }
            Button(s("common.cancel"), role: .cancel) {}
        } message: {
            Text(s("settings.resetBody"))
        }
    }

    // MARK: Accounts

    @ViewBuilder private var accounts: some View {
        let up = model.controller.tunnelStatus.isUp
        Section {
            if up && !model.controller.accounts.isEmpty {
                ForEach(model.controller.accounts) { account in
                    Button {
                        if !account.active { Task { await model.useAccount(account.id) } }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.name.isEmpty ? account.id : account.name).foregroundStyle(.primary)
                                if account.pending {
                                    Text(s("settings.pending")).font(.caption).foregroundStyle(.secondary)
                                } else if !account.address.isEmpty {
                                    Text(s.ltr(account.address)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if account.active {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                                    .accessibilityLabel(s("settings.active"))
                            }
                        }
                    }
                    .swipeActions {
                        if !account.active {
                            Button(s("settings.remove"), role: .destructive) { removing = account }
                        }
                        Button(s("settings.rename")) {
                            newName = account.name
                            renaming = account
                        }
                    }
                    .accessibilityAddTraits(account.active ? .isSelected : [])
                    .settingsRow()
                }
                Button(s("settings.addAccount"), systemImage: "plus") { Task { await model.addAccount() } }
                    .settingsRow()
            } else if let active = model.controller.accounts.first(where: \.active) {
                LabeledContent(s("settings.active"), value: active.name)
                    .settingsRow()
            }
        } header: {
            Text(s("settings.accounts"))
        } footer: {
            if !up { Text(s("settings.accountsConnect")) }
        }
    }

    // MARK: Console

    private var consoleSection: some View {
        Section {
            Group {
                if let console = model.console, console.phase == .signedIn {
                    LabeledContent(s("settings.console"), value: s("settings.consoleSignedIn", ["email": s.ltr(console.email)]))
                } else {
                    LabeledContent(s("settings.console"), value: s("settings.consoleSignedOut"))
                }
                Button(s("settings.deleteAccount"), role: .destructive) { model.showAccountDeletion() }
                    .accessibilityIdentifier("settingsDeleteAccount")
            }
            .settingsRow()
        } footer: {
            Text(s("settings.deleteAccountFooter"))
        }
    }

    // MARK: Diagnostics

    private var diagnosticsSection: some View {
        Section {
            Group {
                Button {
                    Task { await buildDiagnostics(); if let diagnostics { Clipboard.copy(diagnostics) } }
                } label: {
                    Label(s("settings.copyDiagnostics"), systemImage: "doc.on.doc")
                }
                if let diagnostics {
                    ShareLink(item: DiagnosticsFile(text: diagnostics), preview: SharePreview("wantastic-diagnostics.txt")) {
                        Label(s("settings.shareDiagnostics"), systemImage: "square.and.arrow.up")
                    }
                } else {
                    Button {
                        Task { await buildDiagnostics() }
                    } label: {
                        HStack {
                            Label(buildingDiagnostics ? s("settings.diagnosticsPreparing") : s("settings.shareDiagnostics"),
                                  systemImage: "square.and.arrow.up")
                            if buildingDiagnostics { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(buildingDiagnostics)
                }
                Button(s("settings.resetVPN"), role: .destructive) { confirmReset = true }
            }
            .settingsRow()
        } header: {
            Text(s("settings.diagnostics"))
        } footer: {
            Text(s("settings.diagnosticsNotice"))
        }
    }

    private func buildDiagnostics() async {
        buildingDiagnostics = true
        diagnostics = await model.diagnostics()
        buildingDiagnostics = false
    }

    // MARK: About

    private var about: some View {
        Section(s("settings.about")) {
            Group {
                let info = Bundle.main.infoDictionary
                LabeledContent(s("settings.version"),
                               value: "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))")
                LabeledContent(s("settings.core"), value: coreVersion)
                if let memory, memory.ok {
                    LabeledContent(s("settings.memory"), value: s("settings.memoryValue", [
                        "used": s.bytes(memory.physFootprint), "left": s.bytes(memory.available),
                    ]))
                }
                Button(s("settings.licenses")) {
                    if let url = URL(string: "https://github.com/ispapp/wantasticd") { safari = IdentifiedURL(url: url) }
                }
            }
            .settingsRow()
        }
    }
}

private extension View {
    /// A Settings row: callout text, dense padding.
    func settingsRow() -> some View {
        font(.callout).denseRow()
    }
}

/// Diagnostics shared as a .txt file.
struct DiagnosticsFile: Transferable {
    let text: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { file in Data(file.text.utf8) }
            .suggestedFileName("wantastic-diagnostics.txt")
    }
}
