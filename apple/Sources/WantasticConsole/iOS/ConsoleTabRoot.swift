// The native console on iPhone and iPad (ios/APP_PLAN.md section 4.3): new
// views over the same session, stores and strings as the Mac window.
#if os(iOS)
import SwiftUI
import UIKit
import WantasticConsoleAPI
import WantasticKit

/// The Console tab: sign-in, or the sections (a list on iPhone, a sidebar
/// split view on iPad), or the notice after an account deletion.
public struct ConsoleTabRoot: View {
    @State private var session: ConsoleSession

    public init(session: ConsoleSession) {
        _session = State(initialValue: session)
    }

    public var body: some View {
        Group {
            switch session.phase {
            case .starting:
                ProgressView(session.strings("conn.connecting"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .signedOut:
                NavigationStack { ConsoleSignInScreen(session: session) }
            case .signedIn:
                ConsoleSections(session: session)
            case .deleted(let signedOut):
                NavigationStack { DeletedView(session: session, macSignedOut: signedOut) }
            }
        }
        .environment(\.consoleStrings, session.strings)
        .environment(\.layoutDirection, session.strings.layoutDirection)
        .environment(\.locale, session.strings.locale)
        // The account is gone: the deletion the user confirmed went through.
        .sensoryFeedback(.success, trigger: session.phase) { _, new in
            if case .deleted = new { return true }
            return false
        }
        .task { await session.start() }
    }
}

/// The sections the iOS app shows natively; the rest open in Safari.
let nativeIOSSections: [ConsoleSection] = [.overview, .devices, .account, .billing]
let browserIOSSections: [ConsoleSection] = [.topology, .exitNodes, .localAccess, .access]

struct ConsoleSections: View {
    let session: ConsoleSession
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.consoleStrings) private var s
    @State private var selection: ConsoleSection? = nil
    @State private var path = NavigationPath()
    @State private var overview: OverviewStore

    init(session: ConsoleSession) {
        self.session = session
        _overview = State(initialValue: OverviewStore(session: session))
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                NavigationSplitView {
                    List(selection: $selection) { sidebarRows }
                        .denseList()
                        .navigationTitle(s("window.title"))
                } detail: {
                    NavigationStack(path: $path) {
                        screen(selection ?? .overview)
                            .navigationDestination(for: String.self) { id in DeviceDetailScreen(session: session, peerID: id) }
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    List { compactRows }
                        .denseList()
                        .navigationTitle(s("window.title"))
                        .adaptiveTitleDisplay()
                        .navigationDestination(for: ConsoleSection.self) { section in screen(section) }
                        .navigationDestination(for: String.self) { id in DeviceDetailScreen(session: session, peerID: id) }
                        .refreshable { session.refresh() }
                }
            }
        }
        .safeAreaInset(edge: .top) { ConnectionBanner(session: session) }
        .onAppear(perform: takeRequestedSection)
        .onChange(of: session.requestedSection) { takeRequestedSection() }
        .task(id: session.refreshToken) { await overview.run() }
    }

    private func takeRequestedSection() {
        guard let section = session.requestedSection else { return }
        session.requestedSection = nil
        if sizeClass == .regular {
            selection = section
            path = NavigationPath()
        } else {
            path = NavigationPath()
            path.append(section)
        }
    }

    @ViewBuilder private var compactRows: some View {
        Section {
            header.denseRow()
        }
        Section {
            ForEach(nativeIOSSections) { section in
                NavigationLink(value: section) { Label(s(section.titleKey), systemImage: section.symbol) }
                    .accessibilityIdentifier("console-" + section.rawValue)
                    .font(.callout)
                    .denseRow()
            }
        }
        Section(ConsoleTabText.inBrowser(s)) {
            ForEach(browserIOSSections) { section in browserRow(section).font(.callout).denseRow() }
        }
    }

    @ViewBuilder private var sidebarRows: some View {
        ForEach(nativeIOSSections) { section in
            Label(s(section.titleKey), systemImage: section.symbol).tag(section)
        }
        Section(ConsoleTabText.inBrowser(s)) {
            ForEach(browserIOSSections) { section in browserRow(section) }
        }
    }

    private func browserRow(_ section: ConsoleSection) -> some View {
        Button {
            if let page = section.webPage { session.open(page) }
        } label: {
            HStack {
                Label(s(section.titleKey), systemImage: section.symbol).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.forward.app")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(s("nav.opensInBrowser"))
            }
        }
    }

    /// The account name and devices online.
    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.email.isEmpty ? s("window.title") : session.email)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if let summary = overview.summary.value {
                Text(s("overview.devicesValue", ["online": "\(summary.peersOnline)", "total": "\(summary.peersTotal)"]))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func screen(_ section: ConsoleSection) -> some View {
        switch section {
        case .overview:
            OverviewScreen(session: session) { id in
                if sizeClass == .regular { selection = .devices; path = NavigationPath() }
                path.append(id)
            }
        case .devices:
            DevicesScreen(session: session)
        case .account:
            AccountScreen(session: session)
        case .billing:
            BillingScreen(session: session)
        case let other:
            BrowserSectionView(session: session, section: other)
        }
    }
}

/// "In the web console": iOS wording through the console's own catalog
/// (`nav.opensInBrowser` is the Mac's tooltip text).
enum ConsoleTabText {
    static func inBrowser(_ s: ConsoleStrings) -> String { s("nav.opensInBrowser") }
}

// MARK: - Sign-in

/// Email and password, then a code, a CAPTCHA or the passkey hand-off to the
/// browser. No third-party login (guideline 4.8 is not triggered).
struct ConsoleSignInScreen: View {
    let session: ConsoleSession
    @State private var model: SignInModel
    @Environment(\.consoleStrings) private var s
    @FocusState private var focus: Field?

    enum Field: Hashable { case email, password, code, captcha }

    init(session: ConsoleSession) {
        self.session = session
        _model = State(initialValue: SignInModel(session: session))
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 44))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(s("signin.title")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let notice = session.notice, model.step == .credentials {
                        Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            content
            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel(error)
                }
            }
            if let info = model.info {
                Section { Label(info, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            }
            Section {
                Text(s("signin.tunnelNote")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .disabled(model.busy)
        .navigationTitle(s("window.title"))
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .credentials:
            Section {
                TextField(s("signin.email"), text: $model.email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .email)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                SecureField(s("signin.password"), text: $model.password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { Task { await model.submit() } }
                Toggle(s("signin.remember"), isOn: $model.keepSignedIn)
            } footer: {
                Text(s("signin.subtitle"))
            }
            Section {
                submitButton(s("signin.submit"))
                Button(s("signin.forgot")) { model.startReset() }
                Button(s("signin.browser")) { session.open(.login) }
            }
        case .code(let method, let last4, _):
            Section {
                TextField(s("signin.code.field"), text: $model.code)
                    .textContentType(.oneTimeCode)
                    .keyboardType(.numberPad)
                    .font(.title3.monospacedDigit())
                    .focused($focus, equals: .code)
                    .onAppear { focus = .code }
            } header: {
                Text(s("signin.code.title"))
            } footer: {
                Text(codePrompt(method: method, last4: last4))
            }
            Section {
                submitButton(s("signin.code.verify"))
                if method != "totp" {
                    Button(s("signin.code.resend")) { Task { await model.resendCode() } }
                }
                Button(s("signin.back")) { model.back() }
            }
        case .captcha(let problem, _):
            Section {
                if let data = problem?.image {
                    CaptchaWebView(svg: data)
                        .frame(height: 90)
                        .accessibilityLabel(s("signin.captcha.image"))
                }
                TextField(s("signin.captcha.answer"), text: $model.captchaAnswer)
                    .keyboardType(.numbersAndPunctuation)
                    .focused($focus, equals: .captcha)
                    .onAppear { focus = .captcha }
                    .onSubmit { Task { await model.submit() } }
            } header: {
                Text(s("signin.captcha.title"))
            }
            Section {
                submitButton(s("signin.submit"))
                Button(s("signin.back")) { model.back() }
            }
        case .passkey:
            Section {
                Text(s("signin.passkey.body"))
                Button(s("signin.passkey.open")) { model.openPasskeyInBrowser() }
                Button(s("signin.back")) { model.back() }
            } header: {
                Text(s("signin.passkey.title"))
            }
        case .reset:
            PasswordResetSection(model: model.reset) { message in model.finishReset(message: message) } cancel: {
                model.back()
            }
        }
    }

    private func submitButton(_ title: String) -> some View {
        Button {
            Task { await model.submit() }
        } label: {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                if model.busy { ProgressView() }
            }
        }
        .disabled(!model.canSubmit)
    }

    private func codePrompt(method: String, last4: String) -> String {
        switch method {
        case "sms", "whatsapp":
            return last4.isEmpty ? s("signin.code.email") : s("signin.code.phone", ["last4": s.ltr(last4)])
        case "email", "device":
            return s("signin.code.email")
        default:
            return s("signin.code.totp")
        }
    }
}

/// "Set a password": email → code → new password.
struct PasswordResetSection: View {
    @Bindable var model: PasswordReset
    let finished: (String) -> Void
    let cancel: () -> Void
    @Environment(\.consoleStrings) private var s

    var body: some View {
        Section {
            switch model.stage {
            case .email:
                Text(s("reset.intro")).foregroundStyle(.secondary)
                TextField(s("signin.email"), text: $model.email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                if let captcha = model.captcha, let data = captcha.image {
                    CaptchaWebView(svg: data).frame(height: 90).accessibilityLabel(s("signin.captcha.image"))
                    TextField(s("signin.captcha.answer"), text: $model.captchaAnswer)
                }
                action(s("reset.send"), enabled: !model.email.isEmpty) { await model.requestCode() }
            case .code(let phone):
                Text(s("reset.sent", ["phone": s.ltr(phone)])).foregroundStyle(.secondary)
                TextField(s("reset.code"), text: $model.code)
                    .textContentType(.oneTimeCode)
                    .keyboardType(.numberPad)
                action(s("reset.verify"), enabled: model.code.count >= 4) { await model.verifyCode() }
            case .newPassword:
                SecureField(s("reset.newPassword"), text: $model.newPassword).textContentType(.newPassword)
                SecureField(s("reset.confirm"), text: $model.confirmPassword).textContentType(.newPassword)
                if let problem = model.passwordProblem {
                    Text(problem).foregroundStyle(.red).font(.callout)
                }
                action(s("reset.save"), enabled: model.newPassword.count >= 8 && model.newPassword == model.confirmPassword) {
                    await model.savePassword()
                }
            case .done:
                Label(s("reset.done"), systemImage: "checkmark.circle")
                Button(s("signin.back")) { finished(s("reset.done")) }
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            if model.stage != .done {
                Button(s("signin.back")) {
                    model.restart()
                    cancel()
                }
            }
        } header: {
            Text(s("reset.title"))
        }
        .disabled(model.busy)
    }

    private func action(_ title: String, enabled: Bool, run: @escaping @MainActor () async -> Void) -> some View {
        Button {
            Task { await run() }
        } label: {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                if model.busy { ProgressView() }
            }
        }
        .disabled(!enabled)
    }
}
#endif
