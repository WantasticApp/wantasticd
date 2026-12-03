import Foundation
import Observation
import WantasticConsoleAPI
import WantasticKit

/// The native sign-in: email and password, then whatever second step the
/// console asks for (a TOTP, SMS, WhatsApp or email code, a math CAPTCHA, or
/// a passkey, which finishes in the browser in Phase 1).
@MainActor
@Observable
public final class SignInModel {
    public enum Step: Equatable, Sendable {
        case credentials
        /// `method`: totp, sms, whatsapp, email…; `tenantID` when the
        /// console named the account (for Send2FACode).
        case code(method: String, phoneLast4: String, tenantID: String)
        case captcha(CaptchaProblem?, sessionID: String)
        case passkey
        case reset
    }

    public var email = ""
    public var password = ""
    public var keepSignedIn = true
    public var code = ""
    public var captchaAnswer = ""
    public private(set) var step: Step = .credentials
    public private(set) var busy = false
    public private(set) var error: String?
    public private(set) var info: String?
    public let reset: PasswordReset
    private let session: ConsoleSession
    private var loginSessionID = ""

    public init(session: ConsoleSession) {
        self.session = session
        reset = PasswordReset(session: session)
    }

    public var canSubmit: Bool {
        guard !busy else { return false }
        switch step {
        case .credentials: return !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
        case .code: return code.trimmingCharacters(in: .whitespaces).count >= 4
        case .captcha: return !captchaAnswer.trimmingCharacters(in: .whitespaces).isEmpty
        case .passkey, .reset: return false
        }
    }

    public func submit() async {
        guard canSubmit else { return }
        busy = true
        error = nil
        info = nil
        defer { busy = false }
        var request = LoginRequest(email: email.trimmingCharacters(in: .whitespaces), password: password,
                                   rememberMe: keepSignedIn, fingerprint: session.services.tokens.fingerprint(),
                                   sessionId: loginSessionID)
        if case .code = step { request.totpCode = code.trimmingCharacters(in: .whitespaces) }
        if case .captcha = step { request.captchaAnswer = captchaAnswer.trimmingCharacters(in: .whitespaces) }
        do {
            try await session.ensureSocket()
            let response = try await session.api.login(request)
            if !response.sessionId.isEmpty { loginSessionID = response.sessionId }
            await apply(LoginOutcome.from(response), response: response)
        } catch {
            self.error = session.strings.message(for: error)
        }
    }

    func apply(_ outcome: LoginOutcome, response: LoginResponse) async {
        let s = session.strings
        switch outcome {
        case .signedIn(let token, let tenantID, let signedEmail):
            password = ""
            code = ""
            await session.completeSignIn(token: token, tenantID: tenantID,
                                         email: signedEmail.isEmpty ? email : signedEmail, keepSignedIn: keepSignedIn)
        case .needsCode(let method, let last4, let tenantID):
            code = ""
            step = .code(method: method, phoneLast4: last4, tenantID: tenantID)
        case .needsCaptcha(let problem, let sessionID, let message):
            captchaAnswer = ""
            loginSessionID = sessionID.isEmpty ? loginSessionID : sessionID
            step = .captcha(problem, sessionID: loginSessionID)
            if !message.isEmpty, message != "CAPTCHA_REQUIRED" { error = s.codeText(message) ?? nil }
        case .needsPasskey:
            step = .passkey
        case .failed(let message, let code):
            // A wrong code keeps the code step on screen.
            self.code = ""
            let text = s.codeText(code) ?? s.codeText(message) ?? (message.isEmpty ? s("error.session") : message)
            error = text
        }
    }

    /// "Send again": `Send2FACode` when the console named the account,
    /// otherwise a new `TenantLogin` without a code (which sends one).
    public func resendCode() async {
        guard case .code(let method, _, let tenantID) = step, !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            if !tenantID.isEmpty, method == "sms" || method == "whatsapp" {
                let reply = try await session.api.send2FACode(tenantID: tenantID, channel: method)
                if !reply.success { throw ConsoleError.refused(reply.message) }
            } else {
                let request = LoginRequest(email: email.trimmingCharacters(in: .whitespaces), password: password,
                                           rememberMe: keepSignedIn, fingerprint: session.services.tokens.fingerprint(),
                                           sessionId: loginSessionID)
                _ = try await session.api.login(request)
            }
            info = session.strings("signin.code.resent")
        } catch {
            self.error = session.strings.message(for: error)
        }
    }

    public func back() {
        step = .credentials
        code = ""
        captchaAnswer = ""
        error = nil
        info = nil
    }

    public func startReset() {
        reset.email = email
        error = nil
        step = .reset
    }

    /// After a reset: back to the form with the new password to type.
    public func finishReset(message: String) {
        step = .credentials
        password = ""
        info = message
    }

    public func openPasskeyInBrowser() {
        session.open(.login)
    }
}

/// "Set a password": the console's public reset (`RequestPasswordReset` →
/// `VerifyResetCode` → `ResetPassword`). Also how accounts made through the
/// browser's sign-in (no password) get one.
@MainActor
@Observable
public final class PasswordReset {
    public enum Stage: Equatable, Sendable {
        case email
        case code(phone: String)
        case newPassword
        case done
    }

    public var email = ""
    public var code = ""
    public var newPassword = ""
    public var confirmPassword = ""
    public var captchaAnswer = ""
    public private(set) var captcha: CaptchaProblem?
    public private(set) var stage: Stage = .email
    public private(set) var busy = false
    public private(set) var error: String?
    private var resetToken = ""
    private var verifiedToken = ""
    private let session: ConsoleSession

    init(session: ConsoleSession) {
        self.session = session
    }

    public var passwordProblem: String? {
        if newPassword.isEmpty { return nil }
        if newPassword.count < 8 { return session.strings("reset.tooShort") }
        if !confirmPassword.isEmpty && confirmPassword != newPassword { return session.strings("reset.mismatch") }
        return nil
    }

    public func requestCode() async {
        await run {
            try await self.session.ensureSocket()
            let r = try await self.session.api.requestPasswordReset(
                email: self.email.trimmingCharacters(in: .whitespaces),
                captchaID: self.captcha?.problemId ?? "", captchaAnswer: self.captchaAnswer)
            self.captchaAnswer = ""
            if r.captchaRequired {
                self.captcha = r.captchaChallenge
                return
            }
            self.captcha = nil
            if r.rateLimited { throw ConsoleError.rateLimited(r.message, retryAfter: r.retryAfter) }
            if r.accountNotFound { throw ConsoleError.refused(self.session.strings("reset.notFound")) }
            guard r.success, !r.resetToken.isEmpty else { throw ConsoleError.refused(r.message) }
            self.resetToken = r.resetToken
            self.stage = .code(phone: r.phoneMasked)
        }
    }

    public func verifyCode() async {
        await run {
            let r = try await self.session.api.verifyResetCode(resetToken: self.resetToken,
                                                                code: self.code.trimmingCharacters(in: .whitespaces))
            guard r.success, !r.verifiedToken.isEmpty else { throw ConsoleError.refused(r.message) }
            self.verifiedToken = r.verifiedToken
            self.stage = .newPassword
        }
    }

    public func savePassword() async {
        guard passwordProblem == nil, newPassword == confirmPassword, newPassword.count >= 8 else {
            error = passwordProblem ?? session.strings("reset.mismatch")
            return
        }
        await run {
            let r = try await self.session.api.resetPassword(verifiedToken: self.verifiedToken, newPassword: self.newPassword)
            guard r.success else { throw ConsoleError.refused(r.message) }
            self.newPassword = ""
            self.confirmPassword = ""
            self.stage = .done
        }
    }

    public func restart() {
        stage = .email
        code = ""
        newPassword = ""
        confirmPassword = ""
        error = nil
    }

    private func run(_ body: @MainActor () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await body()
        } catch {
            self.error = session.strings.message(for: error)
        }
    }
}
