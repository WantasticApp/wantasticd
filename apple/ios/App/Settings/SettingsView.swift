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
        List {
            accounts
            consoleSection
            Section(s("settings.privacy")) {
                Button { showDeclaration = true } label: {
                    WTIconRow(s("settings.declaration"), symbol: "hand.raised.fill", tint: .direct) { chevron }
                }
                .buttonStyle(.plain)
                .settingsRow()
                Button { safari = IdentifiedURL(url: ConsoleLink.marked(DataDeclaration.privacyPolicyURL)) } label: {
                    WTIconRow(s("settings.privacyPolicy"), symbol: "lock.doc.fill", tint: .direct) { external }
                }
                .settingsRow()
                Button { safari = IdentifiedURL(url: ConsoleLink.marked(DataDeclaration.termsURL)) } label: {
                    WTIconRow(s("settings.terms"), symbol: "doc.text.fill", tint: .direct) { external }
                }
                .settingsRow()
            }
            diagnosticsSection
            Section(s("settings.language")) {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } label: {
                    WTIconRow(s("settings.languageChange"), symbol: "character.bubble.fill", tint: .exit) { external }
                }
                .settingsRow()
            }
            about
        }
        .listStyle(.insetGrouped)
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
                    let name = account.name.isEmpty ? account.id : account.name
                    Button {
                        if !account.active { Task { await model.useAccount(account.id) } }
                    } label: {
                        HStack(spacing: WTSpace.m) {
                            WTInitialsCircle(name)
                            Text(name).font(WTType.rowTitle.weight(.semibold)).foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: WTSpace.s)
                            if account.pending {
                                Text(s("settings.pending")).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                            } else if !account.address.isEmpty {
                                Text(s.ltr(account.address)).font(WTType.rowDetail.monospaced())
                                    .foregroundStyle(WTColor.textSecondary)
                            }
                            Image(systemName: "checkmark")
                                .fontWeight(.semibold)
                                .foregroundStyle(WTColor.accent)
                                .opacity(account.active ? 1 : 0)
                                .accessibilityLabel(s("settings.active"))
                                .accessibilityHidden(!account.active)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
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
                Button { Task { await model.addAccount() } } label: {
                    WTIconRow(s("settings.addAccount"), symbol: "plus", tint: .exit, titleColor: WTColor.accent)
                }
                .buttonStyle(.plain)
                .settingsRow()
            } else if let active = model.controller.accounts.first(where: \.active) {
                HStack(spacing: WTSpace.m) {
                    WTInitialsCircle(active.name)
                    Text(active.name).font(WTType.rowTitle.weight(.semibold))
                    Spacer()
                    Text(s("settings.active")).font(WTType.rowDetail).foregroundStyle(WTColor.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .settingsRow()
            }
        } header: {
            Text(s("settings.accounts"))
        } footer: {
            // Only when there is something to say (an empty footer still
            // adds a gap before Console).
            let error = model.errorContext == .accounts ? model.errorMessage : nil
            if !up || error != nil {
                VStack(alignment: .leading, spacing: WTSpace.xs) {
                    if !up { Text(s("settings.accountsConnect")) }
                    // Account op errors stay under the section they came from.
                    if let error {
                        Text(error).foregroundStyle(WTColor.danger)
                        WTGetHelpButton(s("help.get"))
                    }
                }
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color(uiColor: .tertiaryLabel))
            .flipsForRightToLeftLayoutDirection(true)
            .accessibilityHidden(true)
    }

    private var external: some View {
        Image(systemName: "arrow.up.forward.app")
            .foregroundStyle(WTColor.textSecondary)
            .accessibilityHidden(true)
    }

    // MARK: Console

    private var consoleSection: some View {
        Section {
            Group {
                if let console = model.console, console.phase == .signedIn {
                    WTIconRow(s("settings.consoleSignedIn", ["email": s.ltr(console.email)]), symbol: "person.fill",
                              tint: .relay)
                        .accessibilityElement(children: .combine)
                } else {
                    Button { model.openConsole() } label: {
                        WTIconRow(s("settings.console"), symbol: "person.fill", tint: .relay) {
                            Text(s("settings.consoleSignedOut")).font(WTType.rowDetail)
                                .foregroundStyle(WTColor.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                // App Review 5.1.1(v): never more than one tap away.
                Button(role: .destructive) { model.showAccountDeletion() } label: {
                    WTIconRow(s("settings.deleteAccount"), symbol: "trash.fill", tint: .danger, titleColor: WTColor.danger)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settingsDeleteAccount")
            }
            .settingsRow()
        } header: {
            Text(s("settings.console"))
        } footer: {
            Text(s("settings.deleteAccountFooter"))
        }
    }

    // MARK: Diagnostics

    private var diagnosticsSection: some View {
        Section {
            Button {
                Task { await buildDiagnostics(); if let diagnostics { Clipboard.copy(diagnostics) } }
            } label: {
                WTIconRow(s("settings.copyDiagnostics"), symbol: "doc.on.doc.fill", tint: .devices)
            }
            .buttonStyle(.plain)
            .settingsRow()
            if let diagnostics {
                ShareLink(item: DiagnosticsFile(text: diagnostics), preview: SharePreview("wantastic-diagnostics.txt")) {
                    WTIconRow(s("settings.shareDiagnostics"), symbol: "square.and.arrow.up.fill", tint: .devices)
                }
                .buttonStyle(.plain)
                .settingsRow()
            } else {
                Button {
                    Task { await buildDiagnostics() }
                } label: {
                    WTIconRow(buildingDiagnostics ? s("settings.diagnosticsPreparing") : s("settings.shareDiagnostics"),
                              symbol: "square.and.arrow.up.fill", tint: .devices) {
                        if buildingDiagnostics { ProgressView() }
                    }
                }
                .buttonStyle(.plain)
                .disabled(buildingDiagnostics)
                .settingsRow()
            }
            Button(role: .destructive) { confirmReset = true } label: {
                WTIconRow(s("settings.resetVPN"), symbol: "arrow.counterclockwise", tint: .danger,
                          titleColor: WTColor.danger)
            }
            .buttonStyle(.plain)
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
            let info = Bundle.main.infoDictionary
            valueRow(s("settings.version"), symbol: "info",
                     value: "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))")
            valueRow(s("settings.core"), symbol: "gearshape.fill", value: coreVersion)
            if let memory, memory.ok {
                valueRow(s("settings.memory"), symbol: "memorychip.fill", value: s("settings.memoryValue", [
                    "used": s.bytes(memory.physFootprint), "left": s.bytes(memory.available),
                ]))
            }
            Button {
                if let url = URL(string: "https://github.com/ispapp/wantasticd") { safari = IdentifiedURL(url: url) }
            } label: {
                WTIconRow(s("settings.licenses"), symbol: "text.book.closed.fill", tint: .exitOff) { chevron }
            }
            .buttonStyle(.plain)
            .settingsRow()
        }
    }

    private func valueRow(_ title: String, symbol: String, value: String) -> some View {
        WTIconRow(title, symbol: symbol, tint: .exitOff) {
            Text(value).font(WTType.rowTitle).foregroundStyle(WTColor.textSecondary).lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
        .settingsRow()
    }
}

private extension View {
    /// A Settings row: dense padding.
    func settingsRow() -> some View {
        denseRow()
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
