#if os(macOS)
import AppKit
#endif
import Foundation

// The data declaration guideline 5.4 asks for before the service is used
// (docs/app-store/vpn-consent-screen.md): its own window on first launch,
// before the app saves a VPN configuration, shows the login QR code or makes
// any network request; again from About › "Your data and Wantastic…".

/// Whether this Mac's user accepted the current declaration. Kept in the
/// app's own UserDefaults (the reason PrivacyInfo.xcprivacy declares
/// UserDefaults with CA92.1); never sent anywhere.
public enum DataDeclaration {
    /// Raised when the text changes in a way that matters (a new data
    /// category or recipient), so the window shows once more; wording fixes
    /// leave it.
    /// 2: the text names the Mac's model, time zone and network
    /// interfaces, says that only private-network names are resolved by
    /// Wantastic, uses guideline 5.4's own wording and drops Ask AI (not in
    /// the Mac app).
    public static let currentVersion = 2
    public static let acceptedVersionKey = "dataDeclaration.acceptedVersion"
    public static let acceptedAtKey = "dataDeclaration.acceptedAt"
    /// The full privacy policy, opened by the window's policy button.
    public static let privacyPolicyURL = URL(string: "https://console.wantastic.app/privacy")!
    /// The terms of service (About › Terms of Service).
    public static let termsURL = URL(string: "https://console.wantastic.app/terms")!

    public static func isAccepted(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.integer(forKey: acceptedVersionKey) >= currentVersion
    }

    public static func recordAcceptance(_ defaults: UserDefaults = .standard, now: Date = Date()) {
        defaults.set(currentVersion, forKey: acceptedVersionKey)
        defaults.set(now, forKey: acceptedAtKey)
    }

    /// The window's paragraphs in order: bold lead-in (may be empty) and
    /// the rest. (No Ask AI paragraph: the Mac app has no Ask AI.)
    public static func paragraphs(_ s: TrayStrings) -> [(lead: String, text: String)] {
        [(s("consent.collect.lead"), s("consent.collect")),
         (s("consent.traffic.lead"), s("consent.traffic")),
         (s("consent.use.lead"), s("consent.use"))]
    }
}

#if os(macOS)
/// The declaration's window. `.firstUse` has Continue, which records the
/// acceptance and calls onAccept; closing it otherwise quits the app without
/// saving anything. `.review` (from the About menu) has Close instead.
@MainActor
public final class DataDeclarationWindow: NSObject, NSWindowDelegate {
    public enum Mode { case firstUse, review }

    private let mode: Mode
    private let s: TrayStrings
    private let defaults: UserDefaults
    private let onAccept: () -> Void
    private var window: NSWindow?
    private var accepted = false

    public init(mode: Mode, strings: TrayStrings = .current, defaults: UserDefaults = .standard,
                onAccept: @escaping () -> Void = {}) {
        self.mode = mode
        self.s = strings
        self.defaults = defaults
        self.onAccept = onAccept
        super.init()
    }

    public var isVisible: Bool { window?.isVisible ?? false }

    /// Shows the window centred and in front: the app is a menu-bar app,
    /// so it is activated first.
    public func show() {
        let w = window ?? makeWindow()
        window = w
        NSApp.activate()
        w.center()
        w.makeKeyAndOrderFront(nil)
    }

    private var rightToLeft: Bool { s.language == "ar" }

    /// Internal for the layout test.
    func makeWindow() -> NSWindow {
        let w = DeclarationPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Wantastic"
        // Before acceptance Command-Q declines; afterwards Quit belongs to
        // the tray, which stops the tunnel first.
        w.quitsOnCommandQ = mode == .firstUse
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setAccessibilityTitle(s("consent.title"))

        let width: CGFloat = 480
        var rows: [NSView] = []
        let heading = label(NSAttributedString(string: s("consent.title"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize + 5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraphStyle(),
        ]), width: width)
        heading.setAccessibilityRole(.staticText)
        rows.append(heading)
        for p in DataDeclaration.paragraphs(s) { rows.append(label(paragraph(p.lead, p.text), width: width)) }

        let policy = NSButton(title: s("consent.policy"), target: self, action: #selector(openPolicy))
        policy.bezelStyle = .push
        let main: NSButton
        switch mode {
        case .firstUse:
            main = NSButton(title: s("consent.continue"), target: self, action: #selector(accept))
        case .review:
            main = NSButton(title: s("consent.close"), target: self, action: #selector(closeWindow))
        }
        main.bezelStyle = .push
        main.keyEquivalent = "\r"
        let buttons = NSStackView(views: [policy, main])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        rows.append(buttons)

        let footer = s("consent.translation")
        if !footer.isEmpty {
            rows.append(label(NSAttributedString(string: footer, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraphStyle(),
            ]), width: width))
        }

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        // Heading and the paragraphs, then a wider gap above the buttons.
        stack.setCustomSpacing(20, after: rows[DataDeclaration.paragraphs(s).count])
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 40, bottom: 24, right: 40)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        if rightToLeft { setDirection(.rightToLeft, content) }
        w.contentView = content
        // Tall enough for all of the text: never scrolled.
        w.setContentSize(content.fittingSize)
        w.initialFirstResponder = main
        return w
    }

    private func setDirection(_ d: NSUserInterfaceLayoutDirection, _ v: NSView) {
        v.userInterfaceLayoutDirection = d
        v.subviews.forEach { setDirection(d, $0) }
    }

    private func paragraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = .natural
        p.baseWritingDirection = rightToLeft ? .rightToLeft : .natural
        p.lineSpacing = 2
        return p
    }

    private func paragraph(_ lead: String, _ text: String) -> NSAttributedString {
        let size = NSFont.systemFontSize
        let style = paragraphStyle()
        let out = NSMutableAttributedString()
        if !lead.isEmpty {
            out.append(NSAttributedString(string: lead + " ", attributes: [
                .font: NSFont.boldSystemFont(ofSize: size), .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style,
            ]))
        }
        out.append(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ]))
        return out
    }

    /// Wrapping, selectable text VoiceOver reads in order.
    private func label(_ text: NSAttributedString, width: CGFloat) -> NSTextField {
        let f = NSTextField(wrappingLabelWithString: "")
        f.attributedStringValue = text
        f.isSelectable = true
        // Keeps the bold lead-ins while the text is selected.
        f.allowsEditingTextAttributes = true
        f.preferredMaxLayoutWidth = width
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(equalToConstant: width).isActive = true
        return f
    }

    @objc private func openPolicy() {
        NSWorkspace.shared.open(DataDeclaration.privacyPolicyURL)
    }

    @objc private func accept() {
        accepted = true
        DataDeclaration.recordAcceptance(defaults)
        window?.close()
        onAccept()
    }

    @objc private func closeWindow() {
        window?.close()
    }

    public func windowWillClose(_ notification: Notification) {
        // Declined: quit with nothing saved; it shows again next launch.
        if mode == .firstUse, !accepted { NSApp.terminate(nil) }
    }
}

/// The declaration's window. A menu-bar app has no main menu, so Command-W
/// and Command-Q are handled here.
private final class DeclarationPanel: NSWindow {
    var quitsOnCommandQ = false

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "w":
                performClose(nil)
                return true
            case "q" where quitsOnCommandQ:
                NSApp.terminate(nil)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

#endif
