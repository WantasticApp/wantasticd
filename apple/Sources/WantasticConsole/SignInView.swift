// The window is AppKit-hosted SwiftUI (NSPasteboard, NSImage, WKWebView via
// NSViewRepresentable, navigationSubtitle): macOS only. The stores, session
// and strings beside it build for every platform the package declares.
#if os(macOS)
import AppKit
import SwiftUI
import WantasticConsoleAPI
import WebKit

/// Native sign-in with the account's own email and password (no Sign in
/// with Apple: no third-party login is offered, guideline 4.8).
public struct SignInView: View {
    let session: ConsoleSession
    @State private var model: SignInModel
    @Environment(\.consoleStrings) private var s
    @FocusState private var focus: Field?

    enum Field: Hashable { case email, password, code, captcha }

    public init(session: ConsoleSession) {
        self.session = session
        _model = State(initialValue: SignInModel(session: session))
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(s("signin.title"))
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                if let notice = session.notice, model.step == .credentials {
                    Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
                }
                content
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(error)
                }
                if let info = model.info {
                    Label(info, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
                Text(s("signin.tunnelNote"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 380)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .disabled(model.busy)
        .onAppear { focus = .email }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .credentials:
            credentials
        case .code(let method, let last4, _):
            codeStep(method: method, last4: last4)
        case .captcha(let problem, _):
            captchaStep(problem)
        case .passkey:
            passkeyStep
        case .reset:
            PasswordResetView(model: model.reset) { message in model.finishReset(message: message) } cancel: { model.back() }
        }
    }

    private var credentials: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(s("signin.subtitle")).foregroundStyle(.secondary)
            TextField(s("signin.email"), text: $model.email)
                .textContentType(.username)
                .focused($focus, equals: .email)
                .onSubmit { focus = .password }
            SecureField(s("signin.password"), text: $model.password)
                .textContentType(.password)
                .focused($focus, equals: .password)
                .onSubmit { Task { await model.submit() } }
            Toggle(s("signin.remember"), isOn: $model.keepSignedIn)
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(s("signin.submit")) { Task { await model.submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSubmit)
            }
            Divider()
            Button(s("signin.forgot")) { model.startReset() }
                .buttonStyle(.link)
            Button(s("signin.browser")) { session.open(.login) }
                .buttonStyle(.link)
        }
        .textFieldStyle(.roundedBorder)
    }

    private func codeStep(method: String, last4: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(s("signin.code.title")).font(.headline).accessibilityAddTraits(.isHeader)
            Text(codePrompt(method: method, last4: last4)).foregroundStyle(.secondary)
            TextField(s("signin.code.field"), text: $model.code)
                .textContentType(.oneTimeCode)
                .textFieldStyle(.roundedBorder)
                .font(.title3.monospacedDigit())
                .focused($focus, equals: .code)
                .onAppear { focus = .code }
                .onSubmit { Task { await model.submit() } }
            HStack {
                Button(s("signin.back")) { model.back() }
                if method != "totp" {
                    Button(s("signin.code.resend")) { Task { await model.resendCode() } }
                }
                Spacer()
                Button(s("signin.code.verify")) { Task { await model.submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSubmit)
            }
        }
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

    private func captchaStep(_ problem: CaptchaProblem?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(s("signin.captcha.title")).font(.headline).accessibilityAddTraits(.isHeader)
            if let data = problem?.image {
                CaptchaImage(svg: data)
                    .frame(height: 80)
                    .accessibilityLabel(s("signin.captcha.image"))
            }
            TextField(s("signin.captcha.answer"), text: $model.captchaAnswer)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .captcha)
                .onAppear { focus = .captcha }
                .onSubmit { Task { await model.submit() } }
            HStack {
                Button(s("signin.back")) { model.back() }
                Spacer()
                Button(s("signin.submit")) { Task { await model.submit() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSubmit)
            }
        }
    }

    private var passkeyStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(s("signin.passkey.title")).font(.headline).accessibilityAddTraits(.isHeader)
            Text(s("signin.passkey.body")).foregroundStyle(.secondary)
            HStack {
                Button(s("signin.back")) { model.back() }
                Spacer()
                Button(s("signin.passkey.open")) { model.openPasskeyInBrowser() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// The math CAPTCHA, an SVG: NSImage when it can draw it, else a web view
/// limited to that one image (no script, no network).
struct CaptchaImage: View {
    let svg: Data

    var body: some View {
        if let image = NSImage(data: svg), image.isValid, image.size.width > 0 {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
        } else {
            SVGWebView(svg: svg)
        }
    }
}

struct SVGWebView: NSViewRepresentable {
    let svg: Data

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        // Public API only: the page under the transparent HTML stays clear.
        view.underPageBackgroundColor = .clear
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let html = "<html><body style=\"margin:0;background:transparent\"><img style=\"max-width:100%;max-height:100%\" src=\"data:image/svg+xml;base64,\(svg.base64EncodedString())\"></body></html>"
        view.loadHTMLString(html, baseURL: nil)
    }
}

/// "Set a password": email → code → new password.
struct PasswordResetView: View {
    @Bindable var model: PasswordReset
    let finished: (String) -> Void
    let cancel: () -> Void
    @Environment(\.consoleStrings) private var s

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(s("reset.title")).font(.headline).accessibilityAddTraits(.isHeader)
            switch model.stage {
            case .email:
                Text(s("reset.intro")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextField(s("signin.email"), text: $model.email)
                    .textContentType(.username)
                if let captcha = model.captcha, let data = captcha.image {
                    CaptchaImage(svg: data).frame(height: 80).accessibilityLabel(s("signin.captcha.image"))
                    TextField(s("signin.captcha.answer"), text: $model.captchaAnswer)
                }
                buttons(s("reset.send"), enabled: !model.email.isEmpty) { await model.requestCode() }
            case .code(let phone):
                Text(s("reset.sent", ["phone": s.ltr(phone)])).foregroundStyle(.secondary)
                TextField(s("reset.code"), text: $model.code)
                    .textContentType(.oneTimeCode)
                buttons(s("reset.verify"), enabled: model.code.count >= 4) { await model.verifyCode() }
            case .newPassword:
                SecureField(s("reset.newPassword"), text: $model.newPassword)
                    .textContentType(.newPassword)
                SecureField(s("reset.confirm"), text: $model.confirmPassword)
                    .textContentType(.newPassword)
                if let problem = model.passwordProblem {
                    Text(problem).foregroundStyle(.red).font(.callout)
                }
                buttons(s("reset.save"), enabled: model.newPassword.count >= 8 && model.newPassword == model.confirmPassword) {
                    await model.savePassword()
                }
            case .done:
                Label(s("reset.done"), systemImage: "checkmark.circle")
                Button(s("signin.back")) { finished(s("reset.done")) }
                    .keyboardShortcut(.defaultAction)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(model.busy)
    }

    private func buttons(_ title: String, enabled: Bool, action: @escaping @MainActor () async -> Void) -> some View {
        HStack {
            Button(s("signin.back")) {
                model.restart()
                cancel()
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Button(title) { Task { await action() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!enabled)
        }
    }
}

#endif
