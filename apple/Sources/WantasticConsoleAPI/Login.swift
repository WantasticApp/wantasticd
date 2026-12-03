import Foundation
import WantasticKit

/// `TenantPortalService.TenantLogin`'s request, as the web console sends it.
public struct LoginRequest: Sendable, Equatable, Encodable {
    public var email: String
    public var password: String
    public var totpCode: String
    public var rememberMe: Bool
    public var fingerprint: String
    public var sessionId: String
    public var captchaAnswer: String
    public var passkeyAssertion: String

    public init(email: String, password: String, totpCode: String = "", rememberMe: Bool = true,
                fingerprint: String, sessionId: String = "", captchaAnswer: String = "") {
        self.email = email
        self.password = password
        self.totpCode = totpCode
        self.rememberMe = rememberMe
        self.fingerprint = fingerprint
        self.sessionId = sessionId
        self.captchaAnswer = captchaAnswer
        passkeyAssertion = ""
    }
}

/// A math CAPTCHA: an SVG image (base64) and its id.
public struct CaptchaProblem: Sendable, Equatable, Decodable {
    public var problemId: String
    public var imageBase64: String

    public init(problemId: String, imageBase64: String) {
        self.problemId = problemId
        self.imageBase64 = imageBase64
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        problemId = c.lenient(.problemId, "")
        imageBase64 = c.lenient(.imageBase64, "")
    }

    private enum CodingKeys: String, CodingKey { case problemId, imageBase64 }

    /// The SVG bytes.
    public var image: Data? { Data(base64Encoded: imageBase64) }
}

/// `TenantLoginResponse`.
public struct LoginResponse: Sendable, Equatable, Decodable {
    public var success: Bool
    public var sessionToken: String
    public var tenantId: String
    public var message: String
    public var requiresTotp: Bool
    /// "none", "totp", "sms", "whatsapp", "passkey"
    public var twoFaMethod: String
    public var twoFaPhoneLast4: String
    public var fullName: String
    public var email: String
    public var sessionId: String
    public var captchaChallenge: CaptchaProblem?
    public var captchaRequired: Bool
    public var errorCode: String
    public var requiresPasskey: Bool

    public init(success: Bool = false, sessionToken: String = "", tenantId: String = "", message: String = "",
                requiresTotp: Bool = false, twoFaMethod: String = "", twoFaPhoneLast4: String = "",
                email: String = "", sessionId: String = "", captchaChallenge: CaptchaProblem? = nil,
                captchaRequired: Bool = false, errorCode: String = "", requiresPasskey: Bool = false) {
        self.success = success
        self.sessionToken = sessionToken
        self.tenantId = tenantId
        self.message = message
        self.requiresTotp = requiresTotp
        self.twoFaMethod = twoFaMethod
        self.twoFaPhoneLast4 = twoFaPhoneLast4
        fullName = ""
        self.email = email
        self.sessionId = sessionId
        self.captchaChallenge = captchaChallenge
        self.captchaRequired = captchaRequired
        self.errorCode = errorCode
        self.requiresPasskey = requiresPasskey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        success = c.lenient(.success, false)
        sessionToken = c.lenient(.sessionToken, "")
        tenantId = c.lenient(.tenantId, "")
        message = c.lenient(.message, "")
        requiresTotp = c.lenient(.requiresTotp, false)
        twoFaMethod = c.lenient(.twoFaMethod, "")
        twoFaPhoneLast4 = c.lenient(.twoFaPhoneLast4, "")
        fullName = c.lenient(.fullName, "")
        email = c.lenient(.email, "")
        sessionId = c.lenient(.sessionId, "")
        captchaChallenge = c.lenient(.captchaChallenge)
        captchaRequired = c.lenient(.captchaRequired, false)
        errorCode = c.lenient(.errorCode, "")
        requiresPasskey = c.lenient(.requiresPasskey, false)
    }

    private enum CodingKeys: String, CodingKey {
        case success, sessionToken, tenantId, message, requiresTotp, twoFaMethod, twoFaPhoneLast4, fullName, email
        case sessionId, captchaChallenge, captchaRequired, errorCode, requiresPasskey
    }
}

/// The next step after one `TenantLogin` answer, in the web console's order
/// (`shared/store/auth.ts`): passkey, then code, then CAPTCHA, then failure.
public enum LoginOutcome: Sendable, Equatable {
    case signedIn(token: String, tenantID: String, email: String)
    /// A TOTP, SMS or WhatsApp code is needed. `method` is the answer's
    /// `two_fa_method`; `phoneLast4` is set for sms/whatsapp.
    case needsCode(method: String, phoneLast4: String, tenantID: String)
    case needsCaptcha(CaptchaProblem?, sessionID: String, message: String)
    /// A passkey is the second factor: Phase 1 finishes in the browser.
    case needsPasskey
    case failed(message: String, code: String)

    public static func from(_ r: LoginResponse) -> LoginOutcome {
        if r.requiresPasskey { return .needsPasskey }
        if r.requiresTotp {
            return .needsCode(method: r.twoFaMethod.isEmpty ? "totp" : r.twoFaMethod, phoneLast4: r.twoFaPhoneLast4,
                              tenantID: r.tenantId)
        }
        if !r.success && r.captchaRequired {
            return .needsCaptcha(r.captchaChallenge, sessionID: r.sessionId, message: r.message)
        }
        if !r.success || r.sessionToken.isEmpty {
            return .failed(message: r.message, code: r.errorCode)
        }
        return .signedIn(token: r.sessionToken, tenantID: r.tenantId, email: r.email)
    }
}
