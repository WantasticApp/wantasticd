#if os(macOS)
import AppKit
import SwiftUI
import WantasticConsole
import WantasticConsoleAPI
import WantasticKit

// The rest of the web console's account area (components/account/*.svelte):
// passkeys, alert recipients and onboarding keys, over the same
// TenantPortalService calls.

// MARK: - Passkeys

/// Passkeys of the signed-in user: list, rename, remove. Adding one needs the
/// browser's WebAuthn ceremony for wantastic.app, so "Add a passkey" opens
/// the web console's account page (the app has no associated domain for it).
struct PasskeysCard: View {
    let model: MainWindowModel
    @State private var keys: [PasskeyInfo]?
    @State private var state = ActionState()
    @State private var renaming: PasskeyInfo?
    @State private var newName = ""
    @State private var removing: PasskeyInfo?

    var body: some View {
        let m = model.mac
        MacSection(m("account.passkeys"), footer: m("account.passkeysNote"), accessory: {
            Button(m("account.passkeyAdd")) { model.consoleSession().open(.accountProfile) }
                .buttonStyle(.link).font(.subheadline)
        }) {
            VStack(alignment: .leading, spacing: 0) {
                if let keys {
                    if keys.isEmpty {
                        Text(m("account.passkeysNone")).foregroundStyle(WTColor.textSecondary).padding(14)
                    }
                    ForEach(Array(keys.enumerated()), id: \.element.id) { i, key in
                        if i > 0 { RowDivider(inset: 44) }
                        row(key)
                    }
                } else if state.error == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 50)
                }
                if state.error != nil {
                    ActionFeedback(state: state, help: model.strings("help.get")).padding(14)
                }
            }
        }
        .task { await load() }
        .sheet(item: $renaming) { key in renameSheet(key) }
        .confirmationDialog(m("account.passkeyRemoveTitle", ["name": removing?.name ?? ""]),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            if let key = removing {
                Button(m("account.remove"), role: .destructive) {
                    removing = nil
                    Task {
                        await state.run(nil) {
                            guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                            try await api.deletePasskey(id: key.id)
                        }
                        await load()
                    }
                }
            }
        } message: {
            Text(m("account.passkeyRemoveBody"))
        }
    }

    private func row(_ key: PasskeyInfo) -> some View {
        let m = model.mac
        let d = model.deviceStrings
        return HStack(spacing: 10) {
            Image(systemName: "person.badge.key.fill").foregroundStyle(WTTint.relay.text).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(key.name.isEmpty ? m("account.passkeyUnnamed") : key.name).font(.body.weight(.medium))
                Text([key.createdAt.map { m("account.added", ["age": d.relative($0)]) },
                      key.lastUsedAt.map { m("account.lastUsed", ["age": d.relative($0)]) } ?? m("account.neverUsed"),
                      key.synced ? m("account.synced") : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(WTColor.textSecondary)
            }
            Spacer()
            Button(m("account.rename")) { newName = key.name; renaming = key }.buttonStyle(.borderless)
            Button(m("account.remove")) { removing = key }.buttonStyle(.borderless).foregroundStyle(WTColor.danger)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func renameSheet(_ key: PasskeyInfo) -> some View {
        let m = model.mac
        return VStack(alignment: .leading, spacing: 12) {
            Text(m("account.passkeyRename")).font(.headline)
            TextField("", text: $newName).textFieldStyle(.roundedBorder).frame(width: 300)
            HStack {
                Spacer()
                Button(model.consoleStrings("common.cancel")) { renaming = nil }.keyboardShortcut(.cancelAction)
                Button(m("account.save")) {
                    let name = newName
                    renaming = nil
                    Task {
                        await state.run(nil) {
                            guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                            try await api.renamePasskey(id: key.id, name: name)
                        }
                        await load()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        do {
            keys = try await api.passkeys()
        } catch {
            state.error = ActionState.message(error)
        }
    }
}

// MARK: - Alert recipients

/// Who else gets the device-offline emails (the account email always does).
struct AlertRecipientsCard: View {
    let model: MainWindowModel
    @State private var current: AlertRecipients?
    @State private var draft = ""
    @State private var state = ActionState()
    @State private var loadError: String?

    var body: some View {
        let m = model.mac
        MacSection(m("account.alerts"), footer: m("account.alertsNote")) {
            VStack(alignment: .leading, spacing: 10) {
                if let current {
                    HStack(spacing: 8) {
                        Image(systemName: "envelope.fill").foregroundStyle(WTColor.textSecondary)
                        Text(model.consoleStrings.ltr(current.accountEmail)).font(.subheadline)
                        Text(m("account.alertsAlways")).font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                    ForEach(current.emails, id: \.self) { email in
                        HStack(spacing: 8) {
                            Image(systemName: "bell.fill").foregroundStyle(WTColor.textSecondary)
                            Text(model.consoleStrings.ltr(email)).font(.subheadline)
                            Spacer()
                            if current.canEdit {
                                Button {
                                    save(current.emails.filter { $0 != email })
                                } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(WTColor.textSecondary)
                                .help(m("account.remove"))
                                .accessibilityLabel(m("account.alertsRemove", ["email": email]))
                                .disabled(state.busy)
                            }
                        }
                    }
                    if current.canEdit {
                        let full = current.maxRecipients > 0 && current.emails.count >= current.maxRecipients
                        HStack {
                            TextField(m("account.alertsPlaceholder"), text: $draft)
                                .textFieldStyle(.roundedBorder)
                                .environment(\.layoutDirection, .leftToRight)
                                .onSubmit { add(current) }
                                .disabled(full)
                            Button(m("account.alertsAdd")) { add(current) }
                                .disabled(full || state.busy || !AlertRecipients.isValidEmail(draft))
                        }
                        Text(m("account.alertsCount", ["n": "\(current.emails.count)", "max": "\(current.maxRecipients)"]))
                            .font(.caption).foregroundStyle(WTColor.textSecondary)
                    } else {
                        Text(m("account.alertsReadOnly")).font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                    ActionFeedback(state: state, help: model.strings("help.get"))
                } else if let loadError {
                    InlineError(message: loadError, help: model.strings("help.get"))
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 40)
                }
            }
            .padding(14)
        }
        .task { await load() }
    }

    private func add(_ current: AlertRecipients) {
        let email = draft.trimmingCharacters(in: .whitespaces).lowercased()
        guard AlertRecipients.isValidEmail(email), !current.emails.contains(email) else { return }
        draft = ""
        save(current.emails + [email])
    }

    private func save(_ emails: [String]) {
        Task {
            var saved: AlertRecipients?
            await state.run(model.mac("account.saved")) {
                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                saved = try await api.setAlertRecipients(emails)
            }
            if let saved { current = saved }
        }
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        do {
            current = try await api.alertRecipients()
            loadError = nil
        } catch {
            loadError = ActionState.message(error)
        }
    }
}

// MARK: - Onboarding keys

/// Enrolment keys: a device that presents one joins this account. Create
/// (name, expiry, uses), copy the key or its install command, delete.
struct OnboardingKeysCard: View {
    let model: MainWindowModel
    let tenantID: String
    @State private var tokens: [EnrollmentToken]?
    @State private var state = ActionState()
    @State private var creating = false
    @State private var name = ""
    @State private var days = 30
    @State private var uses = 0
    @State private var deleting: EnrollmentToken?
    @State private var created: EnrollmentToken?

    /// The web's install command (lib/deviceSetupConfig.ts).
    static func unixCommand(_ token: String) -> String {
        "curl -fsSL https://get.wantastic.app/install.sh | sudo sh -s -- --login --token '"
            + token.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    var body: some View {
        let m = model.mac
        MacSection(m("account.keys"), footer: m("account.keysNote"), accessory: {
            Button(m("account.keyNew")) { name = ""; days = 30; uses = 0; creating = true }
                .buttonStyle(.link).font(.subheadline)
        }) {
            VStack(alignment: .leading, spacing: 0) {
                if let created {
                    newKeyBanner(created)
                }
                if let tokens {
                    if tokens.isEmpty {
                        Text(m("account.keysNone")).foregroundStyle(WTColor.textSecondary).padding(14)
                    }
                    ForEach(Array(tokens.enumerated()), id: \.element.id) { i, t in
                        if i > 0 { RowDivider(inset: 44) }
                        row(t)
                    }
                } else if state.error == nil {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 50)
                }
                if state.error != nil {
                    ActionFeedback(state: state, help: model.strings("help.get")).padding(14)
                }
            }
        }
        .task { await load() }
        .sheet(isPresented: $creating) { createSheet }
        .confirmationDialog(m("account.keyDeleteTitle", ["name": deleting?.name ?? ""]),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            if let t = deleting {
                Button(m("account.delete"), role: .destructive) {
                    deleting = nil
                    Task {
                        await state.run(nil) {
                            guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                            try await api.deleteEnrollmentToken(tenantID: tenantID, id: t.id)
                        }
                        if created?.id == t.id { created = nil }
                        await load()
                    }
                }
            }
        } message: {
            Text(m("account.keyDeleteBody"))
        }
    }

    private func newKeyBanner(_ t: EnrollmentToken) -> some View {
        let m = model.mac
        return VStack(alignment: .leading, spacing: 8) {
            Label(m("account.keyCreated", ["name": t.name]), systemImage: "checkmark.circle.fill")
                .foregroundStyle(WTTint.direct.text).font(.subheadline.weight(.medium))
            Text(Self.unixCommand(t.token))
                .font(.caption.monospaced()).textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WTColor.surfaceRaised, in: RoundedRectangle(cornerRadius: 6))
                .environment(\.layoutDirection, .leftToRight)
            HStack {
                Button(m("account.keyCopyCommand")) { model.copy(Self.unixCommand(t.token)) }
                Button(m("account.keyCopy")) { model.copy(t.token) }
                Spacer()
                Button(m("account.dismiss")) { created = nil }.buttonStyle(.borderless)
            }
        }
        .padding(14)
    }

    private func row(_ t: EnrollmentToken) -> some View {
        let m = model.mac
        let d = model.deviceStrings
        let st = t.state()
        let (word, tint): (String, WTTint) = {
            switch st {
            case .active: return (m("account.keyActive"), .direct)
            case .expired: return (m("account.keyExpired"), .exitOff)
            case .usedUp: return (m("account.keyUsedUp"), .exitOff)
            }
        }()
        let usesText = t.maxUses > 0
            ? m("account.keyUses", ["n": "\(t.usageCount)", "max": "\(t.maxUses)"])
            : m("account.keyUsesUnlimited", ["n": "\(t.usageCount)"])
        let expiry = t.expiresAt.map { $0 <= Date() ? m("account.keyExpiredAgo", ["age": d.relative($0)])
                                                    : m("account.keyExpires", ["date": $0.formatted(date: .abbreviated, time: .omitted)]) }
            ?? m("account.keyNoExpiry")
        return HStack(spacing: 10) {
            Image(systemName: "key.fill").foregroundStyle(WTColor.textSecondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(t.name.isEmpty ? m("account.keyUnnamed") : t.name).font(.body.weight(.medium))
                    WTStatusCapsule(word, tint: tint)
                }
                Text([usesText, expiry].joined(separator: " · "))
                    .font(.caption).foregroundStyle(WTColor.textSecondary)
            }
            Spacer()
            if st == .active && !t.token.isEmpty {
                Button(m("account.keyCopyCommand")) { model.copy(Self.unixCommand(t.token)) }.buttonStyle(.borderless)
            }
            Button(m("account.delete")) { deleting = t }.buttonStyle(.borderless).foregroundStyle(WTColor.danger)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var createSheet: some View {
        let m = model.mac
        return VStack(alignment: .leading, spacing: 12) {
            Text(m("account.keyNew")).font(.headline)
            LabeledField(m("account.keyName")) {
                TextField(m("account.keyNamePlaceholder"), text: $name).textFieldStyle(.roundedBorder)
            }
            LabeledField(m("account.keyExpiry")) {
                Picker("", selection: $days) {
                    Text(m("account.keyDays", ["n": "1"])).tag(1)
                    Text(m("account.keyDays", ["n": "7"])).tag(7)
                    Text(m("account.keyDays", ["n": "30"])).tag(30)
                    Text(m("account.keyDays", ["n": "90"])).tag(90)
                    Text(m("account.keyNoExpiry")).tag(0)
                }
                .labelsHidden().fixedSize()
            }
            LabeledField(m("account.keyMaxUses")) {
                Picker("", selection: $uses) {
                    Text(m("account.keyOnce")).tag(1)
                    Text("5").tag(5)
                    Text("10").tag(10)
                    Text("50").tag(50)
                    Text(m("account.keyUnlimited")).tag(0)
                }
                .labelsHidden().fixedSize()
            }
            ActionFeedback(state: state, help: model.strings("help.get"))
            HStack {
                Spacer()
                Button(model.consoleStrings("common.cancel")) { creating = false }.keyboardShortcut(.cancelAction)
                Button(m("account.keyCreate")) {
                    Task {
                        var made: EnrollmentToken?
                        await state.run(nil) {
                            guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                            made = try await api.createEnrollmentToken(tenantID: tenantID,
                                                                       name: name.trimmingCharacters(in: .whitespaces),
                                                                       expiresInDays: days, maxUses: uses)
                        }
                        if let made {
                            created = made
                            creating = false
                            await load()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || state.busy)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        do {
            tokens = try await api.enrollmentTokens(tenantID: tenantID)
        } catch {
            state.error = ActionState.message(error)
        }
    }
}
#endif
