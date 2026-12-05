// The window is AppKit-hosted SwiftUI (NSPasteboard, NSImage, WKWebView via
// NSViewRepresentable, navigationSubtitle): macOS only. The stores, session
// and strings beside it build for every platform the package declares.
#if os(macOS)
import SwiftUI
import WantasticConsoleAPI

/// Account: who is signed in, plan and device count, Sign out, and
/// "Delete account…" (App Review 5.1.1(v)). Profile and security editing
/// stay in the browser in Phase 1.
public struct AccountView: View {
    let session: ConsoleSession
    @State private var store: AccountStore
    @State private var deletion: AccountDeletion?
    @Environment(\.consoleStrings) private var s

    public init(session: ConsoleSession) {
        self.session = session
        _store = State(initialValue: AccountStore(session: session))
    }

    public var body: some View {
        LoadableContent(data: store.account, retry: { await store.refresh() }) { account in
            Form {
                Section {
                    StaleBanner(data: store.account)
                    if !account.fullName.isEmpty { LabeledContent(s("account.name"), value: account.fullName) }
                    LabeledContent(s("account.email"), value: s.ltr(account.email))
                    LabeledContent(s("account.plan"), value: s.tier(store.subscription.value?.tier ?? account.tier))
                    LabeledContent(s("account.devices"), value: account.maxPeers > 0
                        ? s("account.devicesValue", ["count": "\(account.peerCount)", "max": "\(account.maxPeers)"])
                        : s("account.devicesUnlimited", ["count": "\(account.peerCount)"]))
                    LabeledContent(s("account.twoFA"), value: twoFA(account.twoFaMethod))
                    if let last = account.lastLogin { LabeledContent(s("account.lastLogin"), value: s.date(last)) }
                    Button(s("account.editInBrowser")) { session.open(.accountProfile) }
                        .buttonStyle(.link)
                } header: {
                    Text(s("nav.account")).accessibilityAddTraits(.isHeader)
                }

                Section {
                    Button(s("account.signOut")) { Task { await session.signOut() } }
                    Text(s("account.signOutNote")).font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    Text(s("ui.accountDelete.subtitle")).foregroundStyle(.secondary)
                    Button(s("ui.accountDelete.open"), role: .destructive) {
                        deletion = AccountDeletion(account: account, session: session)
                    }
                    .accessibilityHint(s("ui.accountDelete.subtitle"))
                    .needsConnection(session)
                } header: {
                    Text(s("ui.accountDelete.title")).accessibilityAddTraits(.isHeader)
                }
            }
            .formStyle(.grouped)
        }
        .navigationTitle(s("nav.account"))
        .task(id: session.refreshToken) { await store.refresh() }
        .sheet(item: Binding(get: { deletion.map(IdentifiedDeletion.init) }, set: { deletion = $0?.model })) { item in
            DeleteAccountSheet(model: item.model)
        }
    }

    private func twoFA(_ method: String) -> String {
        switch method {
        case "", "none": return s("account.twoFAOff")
        default:
            let key = "twofa." + method
            let text = s(key)
            return text == key ? method : text
        }
    }
}

private struct IdentifiedDeletion: Identifiable {
    let model: AccountDeletion
    var id: ObjectIdentifier { ObjectIdentifier(model) }
}

/// The deletion sheet: what is erased (the web console's text), the email
/// to type, the password (not for passwordless accounts), "Keep my account"
/// as the default and the destructive button enabled only when the email
/// matches.
public struct DeleteAccountSheet: View {
    @Bindable var model: AccountDeletion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.consoleStrings) private var s
    @FocusState private var focus: Field?

    enum Field { case email, password }

    public init(model: AccountDeletion) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(s("ui.accountDelete.dialogTitle"), systemImage: "exclamationmark.triangle.fill")
                .font(.title3.bold())
                .foregroundStyle(.red)
                .accessibilityAddTraits(.isHeader)
            Text(s("ui.accountDelete.dialogNote", ["email": s.ltr(model.email)]))
            Text(s("ui.accountDelete.whatHappens")).font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(["devices", "data", "team", "billing"], id: \.self) { key in
                    Label(s("ui.accountDelete." + key), systemImage: "minus")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            TextField(s("ui.accountDelete.typeEmail", ["email": s.ltr(model.email)]), text: $model.typedEmail)
                .textFieldStyle(.roundedBorder)
                .textContentType(.username)
                .focused($focus, equals: .email)
                .accessibilityLabel(s("ui.accountDelete.typeEmail", ["email": model.email]))
            if model.showsPassword {
                SecureField(s("ui.accountDelete.password"), text: $model.password)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
            } else {
                Text(s("accountDelete.passwordless")).font(.callout).foregroundStyle(.secondary)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.offerBrowser {
                Button(s("accountDelete.inBrowser")) {
                    model.openInBrowser()
                    dismiss()
                }
                .buttonStyle(.link)
            }
            HStack {
                if model.deleting {
                    ProgressView().controlSize(.small)
                    Text(s("ui.accountDelete.deleting")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(s("ui.accountDelete.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(s("ui.accountDelete.confirm"), role: .destructive) {
                    Task {
                        if await model.delete() { dismiss() }
                    }
                }
                .disabled(!model.canDelete)
                .needsConnection(model.session)
            }
        }
        .padding(24)
        .frame(width: 480)
        .disabled(model.deleting)
        .interactiveDismissDisabled(model.deleting)
        .onAppear { focus = .email }
    }
}

/// Billing: plan and status only. No purchase, price, upgrade button,
/// checkout, billing portal or link to the web billing page (guidelines
/// 3.1.1 and 3.1.3; the section has no "Open in browser" either).
public struct BillingView: View {
    let session: ConsoleSession
    @State private var store: AccountStore
    @Environment(\.consoleStrings) private var s

    public init(session: ConsoleSession) {
        self.session = session
        _store = State(initialValue: AccountStore(session: session))
    }

    public var body: some View {
        LoadableContent(data: store.subscription, retry: { await store.refresh() }) { sub in
            Form {
                Section {
                    StaleBanner(data: store.subscription)
                    LabeledContent(s("billing.plan"), value: s.tier(sub.tier))
                    if !sub.status.isEmpty {
                        LabeledContent(s("billing.status"), value: s.subscriptionStatus(sub.status))
                    }
                    if let trial = sub.trialEnd, trial > Date() {
                        LabeledContent(s("billing.trialEnds"), value: s.date(trial))
                    }
                    if let end = sub.currentPeriodEnd {
                        LabeledContent(sub.cancelAtPeriodEnd ? s("billing.ends") : s("billing.renews"), value: s.date(end))
                    }
                } header: {
                    Text(s("nav.billing")).accessibilityAddTraits(.isHeader)
                }
            }
            .formStyle(.grouped)
        }
        .navigationTitle(s("nav.billing"))
        .task(id: session.refreshToken) { await store.refresh() }
    }
}

#endif
