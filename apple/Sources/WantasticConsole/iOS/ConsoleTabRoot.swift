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
/// No Billing screen: Account has the plan and the one web billing button.
let nativeIOSSections: [ConsoleSection] = [.overview, .devices, .account]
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
                        Group {
                            if let selection {
                                screen(selection)
                            } else {
                                dashboard
                            }
                        }
                        .navigationDestination(for: String.self) { id in deviceScreen(id) }
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    dashboard
                        .navigationDestination(for: ConsoleSection.self) { section in screen(section) }
                        .navigationDestination(for: String.self) { id in deviceScreen(id) }
                }
            }
        }
        .safeAreaInset(edge: .top) { ConnectionBanner(session: session) }
        .onAppear(perform: takeRequests)
        .onChange(of: session.requestedSection) { takeRequests() }
        .onChange(of: session.requestedDevice) { takeRequests() }
        .task(id: session.refreshToken) { await overview.run() }
    }

    /// A device: the device pages when the app provides their hooks
    /// (always in the iOS app), else the plain detail.
    @ViewBuilder private func deviceScreen(_ id: String) -> some View {
        if let host = session.deviceHost {
            DevicePageScreen(session: session, host: host, peerID: id)
        } else {
            DeviceDetailScreen(session: session, peerID: id)
        }
    }

    /// The root: account card, tiles, Manage, In the web console.
    private var dashboard: some View {
        List {
            ConsoleDashboardList(session: session, overview: overview) { section in open(section) }
        }
        .listStyle(.insetGrouped)
        .denseList()
        .contentMargins(.top, WTSpace.s, for: .scrollContent)
        .navigationTitle(s("window.title"))
        .adaptiveTitleDisplay()
        .refreshable {
            session.refresh()
            await overview.refresh()
        }
    }

    private func open(_ section: ConsoleSection) {
        if sizeClass == .regular {
            selection = section
            path = NavigationPath()
        } else {
            path.append(section)
        }
    }

    private func takeRequests() {
        if let section = session.requestedSection {
            session.requestedSection = nil
            path = NavigationPath()
            if sizeClass == .regular {
                selection = section
            } else {
                path.append(section)
            }
        }
        if let device = session.requestedDevice {
            session.requestedDevice = nil
            path = NavigationPath()
            if sizeClass == .regular {
                selection = .devices
            } else {
                path.append(ConsoleSection.devices)
            }
            path.append(device)
        }
    }

    @ViewBuilder private var sidebarRows: some View {
        ForEach(nativeIOSSections) { section in
            WTIconRow(s(section.titleKey), symbol: section.symbol, tint: ConsoleDashboardList.tint(section))
                .tag(section)
                .accessibilityIdentifier("console-" + section.rawValue)
        }
        Section(ConsoleTabText.inBrowser(s)) {
            ForEach(browserIOSSections) { section in ConsoleBrowserRow(session: session, section: section) }
        }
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
                // The explanatory card (Reminders): what signing in here does.
                VStack(spacing: WTSpace.m) {
                    WTIconCircle("rectangle.3.group.fill", tint: .exit, size: 56, gradient: true)
                    Text(s("signin.title"))
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(s("signin.tunnelNote"))
                        .font(WTType.body)
                        .foregroundStyle(WTColor.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let notice = session.notice, model.step == .credentials {
                        Label(notice, systemImage: "info.circle")
                            .font(WTType.body)
                            .foregroundStyle(WTColor.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .wtCard()
                .dashboardRow(bottom: 0)
            }
            content
            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityLabel(error)
                    WTGetHelpButton(s("common.getHelp"))
                }
            }
            if let info = model.info {
                Section { Label(info, systemImage: "checkmark.circle").foregroundStyle(WTColor.textSecondary) }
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
                    .dashboardRow(bottom: WTSpace.s)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: WTSpace.l) { secondaryLinks }
                    VStack(spacing: WTSpace.s) { secondaryLinks }
                }
                .frame(maxWidth: .infinity)
                .dashboardRow(bottom: 0)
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
                    .dashboardRow(bottom: WTSpace.s)
            }
            Section {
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
                    .dashboardRow(bottom: WTSpace.s)
            }
            Section {
                Button(s("signin.back")) { model.back() }
            }
        case .passkey:
            Section {
                Text(s("signin.passkey.body"))
            } header: {
                Text(s("signin.passkey.title"))
            }
            Section {
                Button {
                    model.openPasskeyInBrowser()
                } label: {
                    Text(s("signin.passkey.open")).font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                }
                .controlSize(.large)
                .wtProminentButton(tint: WTColor.accent)
                .dashboardRow(bottom: WTSpace.s)
            }
            Section {
                Button(s("signin.back")) { model.back() }
            }
        case .reset:
            PasswordResetSection(model: model.reset) { message in model.finishReset(message: message) } cancel: {
                model.back()
            }
        }
    }

    /// The screen's one prominent button.
    private func submitButton(_ title: String) -> some View {
        Button {
            Task { await model.submit() }
        } label: {
            HStack(spacing: WTSpace.s) {
                if model.busy { ProgressView().tint(.white) }
                Text(title)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .controlSize(.large)
        .wtProminentButton(tint: WTColor.accent)
        .disabled(!model.canSubmit)
        .accessibilityIdentifier("consoleSignInSubmit")
    }

    /// "Forgot password?" and "Use browser": plain buttons (bordered when
    /// the user asked for button shapes).
    @ViewBuilder private var secondaryLinks: some View {
        Button(s("signin.forgot")) { model.startReset() }
            .modifier(LinkButtonStyle())
        Button(s("signin.browser")) { session.open(.login) }
            .modifier(LinkButtonStyle())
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

private struct LinkButtonStyle: ViewModifier {
    @Environment(\.accessibilityShowButtonShapes) private var shapes

    func body(content: Content) -> some View {
        if shapes {
            content.buttonStyle(.bordered).font(WTType.body)
        } else {
            content.buttonStyle(.borderless).font(WTType.body)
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
                WTGetHelpButton(s("common.getHelp"))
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
