#if os(macOS)
import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import WantasticConsole
import WantasticConsoleAPI
import WantasticKit

/// Console › Account for the Mac: who is signed in, the plan and its usage
/// with the one subscription button (web checkout), profile, password,
/// two-factor with an in-app QR code, signed-in sessions with sign out,
/// recent sign-ins, Sign out and Delete account. Every call is the web
/// console's own (console/src/shared/store/account.ts).
struct MacAccountView: View {
    let model: MainWindowModel
    let session: ConsoleSession
    @State private var store: AccountStore
    @State private var deletion: AccountDeletion?

    init(model: MainWindowModel, session: ConsoleSession) {
        self.model = model
        self.session = session
        _store = State(initialValue: AccountStore(session: session))
    }

    var body: some View {
        LoadableContent(data: store.account, retry: { await store.refresh() }) { account in
            ScrollView {
                VStack(alignment: .leading, spacing: MacScale.sectionGap) {
                    StaleBanner(data: store.account)
                    header(account)
                    PlanCard(model: model, session: session, account: account, subscription: store.subscription.value)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: MacScale.sectionGap) {
                            VStack(spacing: MacScale.sectionGap) {
                                ProfileCard(model: model, account: account) { await store.refresh() }
                                if !account.passwordless { PasswordCard(model: model) }
                            }
                            .frame(minWidth: 340)
                            VStack(spacing: MacScale.sectionGap) {
                                TwoFactorCard(model: model) { await store.refresh() }
                            }
                            .frame(minWidth: 340)
                        }
                        VStack(spacing: MacScale.sectionGap) {
                            ProfileCard(model: model, account: account) { await store.refresh() }
                            if !account.passwordless { PasswordCard(model: model) }
                            TwoFactorCard(model: model) { await store.refresh() }
                        }
                    }
                    PasskeysCard(model: model)
                    AlertRecipientsCard(model: model)
                    OnboardingKeysCard(model: model, tenantID: account.tenantId)
                    SessionsCard(model: model)
                    SignInsCard(model: model, session: session)
                    signOutAndDelete(account)
                }
                .macPane(maxWidth: 1000)
            }
        }
        .task(id: session.refreshToken) { await store.refresh() }
        .sheet(item: Binding(get: { deletion.map(DeletionItem.init) }, set: { deletion = $0?.model })) { item in
            DeleteAccountSheet(model: item.model)
        }
    }

    private func header(_ account: AccountInfo) -> some View {
        let name = account.fullName.isEmpty ? account.email : account.fullName
        return HStack(spacing: 14) {
            Text(initials(name))
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Viz.series1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.title2.bold())
                Text(model.consoleStrings.ltr(account.email)).foregroundStyle(WTColor.textSecondary).textSelection(.enabled)
                if AccountDisplayName.isHuman(account.accountName) && account.accountName != name {
                    Text(account.accountName).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                }
            }
            Spacer()
        }
    }

    private func initials(_ name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "@" || $0 == "." }).prefix(2)
        let letters = parts.compactMap(\.first).map(String.init).joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    private func signOutAndDelete(_ account: AccountInfo) -> some View {
        let c = model.consoleStrings
        return VStack(alignment: .leading, spacing: MacScale.sectionGap) {
            MacSection(c("account.signOut"), footer: c("account.signOutNote")) {
                HStack {
                    Text(model.mac("account.signOutDetail")).foregroundStyle(WTColor.textSecondary)
                    Spacer()
                    Button(c("account.signOut")) { Task { await session.signOut() } }
                }
                .padding(14)
            }
            MacSection(c("ui.accountDelete.title"), footer: c("ui.accountDelete.subtitle")) {
                HStack {
                    Text(model.mac("account.deleteDetail")).foregroundStyle(WTColor.textSecondary)
                    Spacer()
                    Button(c("ui.accountDelete.open"), role: .destructive) {
                        deletion = AccountDeletion(account: account, session: session)
                    }
                }
                .padding(14)
            }
        }
    }
}

private struct DeletionItem: Identifiable {
    let model: AccountDeletion
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}

// MARK: - Plan and usage

/// Plan, status, renewal and device usage, with one button: Upgrade on the
/// free plan, Manage subscription otherwise. Both open the web billing page.
struct PlanCard: View {
    let model: MainWindowModel
    let session: ConsoleSession
    let account: AccountInfo
    let subscription: SubscriptionStatus?

    var body: some View {
        let c = model.consoleStrings
        let m = model.mac
        let tier = subscription?.tier ?? account.tier
        let free = tier == .free
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(m("account.planTitle")).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(c.tier(tier)).font(.title2.weight(.semibold))
                        if let status = subscription?.status, !status.isEmpty {
                            Text(c.subscriptionStatus(status)).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                        }
                    }
                    if let line = renewal { Text(line).font(.caption).foregroundStyle(WTColor.textSecondary) }
                }
                Spacer()
                Button {
                    session.open(.billing)
                } label: {
                    Label(free ? m("account.upgrade") : m("account.manageSubscription"), systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.borderedProminent)
                .help(m("account.billingHelp"))
                .accessibilityIdentifier("account-billing")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(m("account.usage")).font(.subheadline)
                    Spacer()
                    Text(account.maxPeers > 0
                         ? c("account.devicesValue", ["count": "\(account.peerCount)", "max": "\(account.maxPeers)"])
                         : c("account.devicesUnlimited", ["count": "\(account.peerCount)"]))
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                }
                if account.maxPeers > 0 {
                    let fraction = Double(account.peerCount) / Double(account.maxPeers)
                    UsageBar(fraction: min(1, fraction), warnAt: 0.8, dangerAt: 0.95)
                    if fraction >= 0.8 {
                        Label(m("account.nearLimit"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(WTColor.textSecondary)
                    }
                }
            }
        }
        .padding(18)
        .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(WTColor.hairline))
    }

    private var renewal: String? {
        let c = model.consoleStrings
        guard let sub = subscription else { return nil }
        if let trial = sub.trialEnd, trial > Date() { return c("billing.trialEnds") + " " + c.date(trial) }
        if let end = sub.currentPeriodEnd { return (sub.cancelAtPeriodEnd ? c("billing.ends") : c("billing.renews")) + " " + c.date(end) }
        return nil
    }
}

// MARK: - Shared form pieces

/// A one-shot action's state: busy, a confirmation, or the error with Get help.
@MainActor
@Observable
final class ActionState {
    var busy = false
    var error: String?
    var done: String?

    func run(_ success: String?, _ work: @escaping () async throws -> Void) async {
        busy = true
        error = nil
        done = nil
        defer { busy = false }
        do {
            try await work()
            done = success
        } catch {
            self.error = Self.message(error)
        }
    }

    static func message(_ error: Error) -> String {
        if let e = error as? ConsoleError {
            switch e {
            case .refused(let text): return text
            default: break
            }
        }
        return error.localizedDescription
    }
}

struct ActionFeedback: View {
    let state: ActionState
    let help: String

    var body: some View {
        if let error = state.error {
            InlineError(message: error, help: help)
        } else if let done = state.done {
            Label(done, systemImage: "checkmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(WTTint.direct.text)
        }
    }
}

// MARK: - Profile

struct ProfileCard: View {
    let model: MainWindowModel
    let account: AccountInfo
    let reload: () async -> Void
    @State private var name = ""
    @State private var phone = ""
    @State private var company = ""
    @State private var language = ""
    @State private var state = ActionState()

    /// The console's languages (the web's language menu).
    static let languages: [(code: String, name: String)] = [
        ("en", "English"), ("fr", "Français"), ("es", "Español"), ("de", "Deutsch"), ("ar", "العربية"),
        ("ru", "Русский"), ("zh", "中文"),
    ]

    var body: some View {
        let m = model.mac
        let changed = name != account.fullName || phone != account.phone || company != account.company
            || language != account.preferredLanguage
        MacSection(m("account.profile")) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledField(m("account.fullName")) { TextField("", text: $name).textFieldStyle(.roundedBorder) }
                LabeledField(m("account.phone")) {
                    TextField("", text: $phone).textFieldStyle(.roundedBorder).environment(\.layoutDirection, .leftToRight)
                }
                LabeledField(m("account.company")) { TextField("", text: $company).textFieldStyle(.roundedBorder) }
                LabeledField(m("account.language")) {
                    Picker("", selection: $language) {
                        Text(m("account.languageUnset")).tag("")
                        ForEach(Self.languages, id: \.code) { l in Text(l.name).tag(l.code) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                LabeledField(model.consoleStrings("account.email")) {
                    Text(model.consoleStrings.ltr(account.email)).foregroundStyle(WTColor.textSecondary).textSelection(.enabled)
                }
                ActionFeedback(state: state, help: model.strings("help.get"))
                HStack {
                    Spacer()
                    if state.busy { ProgressView().controlSize(.small) }
                    Button(m("account.save")) {
                        Task {
                            await state.run(m("account.saved")) {
                                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                                try await api.updateProfile(fullName: name.trimmingCharacters(in: .whitespaces),
                                                            phone: phone.trimmingCharacters(in: .whitespaces),
                                                            company: company.trimmingCharacters(in: .whitespaces),
                                                            language: language)
                            }
                            if state.error == nil { await reload() }
                        }
                    }
                    .disabled(!changed || state.busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(14)
        }
        .onAppear {
            name = account.fullName
            phone = account.phone
            company = account.company
            language = account.preferredLanguage
        }
    }
}

struct LabeledField<Content: View>: View {
    let label: String
    let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(WTColor.textSecondary)
            content
        }
    }
}

// MARK: - Password

struct PasswordCard: View {
    let model: MainWindowModel
    @State private var current = ""
    @State private var new = ""
    @State private var confirm = ""
    @State private var state = ActionState()

    var body: some View {
        let m = model.mac
        let tooShort = !new.isEmpty && new.count < 12
        let mismatch = !confirm.isEmpty && confirm != new
        MacSection(m("account.password")) {
            VStack(alignment: .leading, spacing: 10) {
                LabeledField(m("account.currentPassword")) { SecureField("", text: $current).textFieldStyle(.roundedBorder) }
                LabeledField(m("account.newPassword")) { SecureField("", text: $new).textFieldStyle(.roundedBorder) }
                LabeledField(m("account.confirmPassword")) { SecureField("", text: $confirm).textFieldStyle(.roundedBorder) }
                if tooShort || mismatch {
                    Text(tooShort ? m("account.passwordShort") : m("account.passwordMismatch"))
                        .font(.caption).foregroundStyle(WTColor.textSecondary)
                }
                ActionFeedback(state: state, help: model.strings("help.get"))
                HStack {
                    Spacer()
                    if state.busy { ProgressView().controlSize(.small) }
                    Button(m("account.changePassword")) {
                        Task {
                            await state.run(m("account.passwordChanged")) {
                                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                                try await api.changePassword(current: current, new: new)
                            }
                            if state.error == nil {
                                current = ""
                                new = ""
                                confirm = ""
                            }
                        }
                    }
                    .disabled(current.isEmpty || new.count < 12 || new != confirm || state.busy)
                }
            }
            .padding(14)
        }
    }
}

// MARK: - Two-factor

struct TwoFactorCard: View {
    let model: MainWindowModel
    let reload: () async -> Void
    @State private var settings: TwoFASettings?
    @State private var loadError: String?
    @State private var setup: TOTPSetup?
    @State private var code = ""
    @State private var state = ActionState()
    @State private var confirmOff = false

    var body: some View {
        let m = model.mac
        MacSection(m("account.twoFactor"), footer: m("account.twoFactorNote")) {
            VStack(alignment: .leading, spacing: 12) {
                if let settings {
                    HStack(spacing: 8) {
                        Image(systemName: settings.enabled && settings.currentMethod != "none" ? "lock.shield.fill" : "lock.open")
                            .foregroundStyle(settings.enabled && settings.currentMethod != "none" ? WTTint.direct.text : WTColor.textSecondary)
                        Text(statusText(settings)).font(.body.weight(.medium))
                        Spacer()
                    }
                    if let setup {
                        totpSetup(setup)
                    } else {
                        HStack(spacing: 8) {
                            if !settings.usesAuthenticatorApp {
                                Button(m("account.setUpApp")) { begin() }.buttonStyle(.borderedProminent)
                            }
                            if settings.currentMethod != "email" && settings.availableMethods.contains("email") {
                                Button(m("account.useEmail")) { set("email") }.buttonStyle(.bordered)
                            }
                            if settings.enabled && settings.currentMethod != "none" {
                                Button(m("account.turnOff"), role: .destructive) { confirmOff = true }.buttonStyle(.bordered)
                            }
                            Spacer()
                            if state.busy { ProgressView().controlSize(.small) }
                        }
                        .disabled(state.busy)
                    }
                    ActionFeedback(state: state, help: model.strings("help.get"))
                } else if let loadError {
                    InlineError(message: loadError, help: model.strings("help.get"))
                    Button(model.deviceStrings("state.tryAgain")) { Task { await load() } }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(14)
        }
        .task { await load() }
        .confirmationDialog(m("account.turnOffTitle"), isPresented: $confirmOff) {
            Button(m("account.turnOff"), role: .destructive) { set("none") }
        } message: {
            Text(m("account.turnOffBody"))
        }
    }

    private func statusText(_ s: TwoFASettings) -> String {
        let m = model.mac
        guard s.enabled, s.currentMethod != "none" else { return m("account.twoFactorOff") }
        switch s.currentMethod {
        case "totp": return m("account.twoFactorApp")
        case "email": return m("account.twoFactorEmail")
        default: return m("account.twoFactorOther", ["method": s.currentMethod])
        }
    }

    @ViewBuilder private func totpSetup(_ setup: TOTPSetup) -> some View {
        let m = model.mac
        HStack(alignment: .top, spacing: 16) {
            QRImage(text: setup.provisioningURL)
                .frame(width: 148, height: 148)
                .accessibilityLabel(m("account.qrLabel"))
            VStack(alignment: .leading, spacing: 8) {
                Text(m("account.scanQR")).fixedSize(horizontal: false, vertical: true)
                Text(m("account.orKey")).font(.caption).foregroundStyle(WTColor.textSecondary)
                ltrText(setup.groupedSecret).font(.callout.monospaced()).textSelection(.enabled)
                TextField(m("account.code"), text: $code)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.monospacedDigit())
                    .frame(maxWidth: 160)
                    .onSubmit { enable(setup) }
                HStack {
                    Button(m("account.turnOn")) { enable(setup) }
                        .buttonStyle(.borderedProminent)
                        .disabled(code.filter(\.isNumber).count != 6 || state.busy)
                    Button(model.deviceStrings("common.cancel")) {
                        self.setup = nil
                        code = ""
                    }
                    if state.busy { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        do {
            settings = try await api.twoFactor()
            loadError = nil
        } catch {
            loadError = ActionState.message(error)
        }
    }

    private func begin() {
        Task {
            await state.run(nil) {
                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                setup = try await api.setupTOTP()
            }
        }
    }

    private func enable(_ setup: TOTPSetup) {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return }
        Task {
            await state.run(model.mac("account.twoFactorOn")) {
                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                try await api.enableTOTP(secret: setup.secret, code: digits)
            }
            if state.error == nil {
                self.setup = nil
                code = ""
                await load()
                await reload()
            }
        }
    }

    private func set(_ method: String) {
        Task {
            await state.run(method == "none" ? model.mac("account.twoFactorOffDone") : model.mac("account.saved")) {
                guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                try await api.setTwoFactor(method: method)
            }
            await load()
            await reload()
        }
    }
}

/// A QR code drawn on the Mac from text (the otpauth:// link): crisp at any
/// size, never sent anywhere.
struct QRImage: View {
    let text: String

    var body: some View {
        if let image = Self.make(text) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(8)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
        } else {
            RoundedRectangle(cornerRadius: 8).fill(WTColor.hairline)
        }
    }

    static func make(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

// MARK: - Sessions

struct SessionsCard: View {
    let model: MainWindowModel
    @State private var sessions: [TenantSession]?
    @State private var error: String?
    @State private var ending: TenantSession?
    @State private var state = ActionState()

    var body: some View {
        let m = model.mac
        MacSection(m("account.sessions"), footer: m("account.sessionsNote")) {
            if let sessions {
                if sessions.isEmpty {
                    Text(m("account.noSessions")).foregroundStyle(WTColor.textSecondary).padding(14)
                }
                ForEach(Array(sessions.enumerated()), id: \.element.id) { i, s in
                    if i > 0 { RowDivider(inset: 46) }
                    row(s)
                }
                if state.error != nil {
                    ActionFeedback(state: state, help: model.strings("help.get")).padding(14)
                }
            } else if let error {
                VStack(alignment: .leading) {
                    InlineError(message: error, help: model.strings("help.get"))
                    Button(model.deviceStrings("state.tryAgain")) { Task { await load() } }
                }
                .padding(14)
            } else {
                ProgressView().controlSize(.small).padding(14)
            }
        }
        .task { await load() }
        .confirmationDialog(m("account.endSessionTitle"), isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } })) {
            Button(m("account.endSession"), role: .destructive) {
                guard let s = ending else { return }
                Task {
                    await state.run(nil) {
                        guard let api = model.pagesAPI else { throw ConsoleError.badReply }
                        try await api.endSession(id: s.id)
                    }
                    await load()
                }
            }
        } message: {
            Text(m("account.endSessionBody"))
        }
    }

    private func row(_ s: TenantSession) -> some View {
        let m = model.mac
        let c = model.consoleStrings
        return HStack(spacing: 10) {
            Image(systemName: s.isApp ? "app.badge" : (s.deviceType.lowercased().contains("mobile") ? "iphone" : "desktopcomputer"))
                .foregroundStyle(WTColor.textSecondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(s.clientName ?? m("account.unknownBrowser")).font(.body.weight(.medium))
                    if s.isCurrent { WTStatusCapsule(m("account.thisSession"), tint: .direct) }
                }
                Text([s.ipAddress.isEmpty ? nil : c.ltr(s.ipAddress),
                      s.lastActivity.map { m("account.lastActive", ["when": c.relative($0)]) }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(WTColor.textSecondary)
            }
            Spacer()
            if !s.isCurrent {
                Button(m("account.endSession")) { ending = s }
                    .controlSize(.small)
                    .disabled(state.busy)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func load() async {
        guard let api = model.pagesAPI else { return }
        do {
            sessions = try await api.sessions().sorted {
                if $0.isCurrent != $1.isCurrent { return $0.isCurrent }
                return ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast)
            }
            error = nil
        } catch {
            self.error = ActionState.message(error)
        }
    }
}

// MARK: - Recent sign-ins

/// The console's last sign-ins (the dashboard's "login" activity, folded);
/// there is no longer sign-in history in the console API.
struct SignInsCard: View {
    let model: MainWindowModel
    let session: ConsoleSession
    @State private var items: [DashboardActivity]?

    var body: some View {
        let groups = ActivityGroup.group((items ?? []).filter { $0.type == "login" })
        if items != nil {
            MacSection(model.mac("account.signIns"), footer: model.mac("account.signInsNote")) {
                if groups.isEmpty {
                    Text(model.consoleStrings("overview.activityNone")).foregroundStyle(WTColor.textSecondary).padding(14)
                }
                ForEach(Array(groups.prefix(8).enumerated()), id: \.element.id) { i, g in
                    if i > 0 { RowDivider(inset: 44) }
                    ActivityRow(model: model, group: g)
                }
            }
        }
        Color.clear.frame(height: 0)
            .task { items = (try? await session.api.dashboardSummary())?.activity ?? [] }
    }
}
#endif
