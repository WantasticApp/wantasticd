import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticKit
import WantasticTray

/// The data declaration (guideline 5.4), the Mac's text from the same
/// source (`DataDeclaration.paragraphs`, the tray's `consent.*` keys).
/// `.firstUse` is a full-screen cover with Continue and no Decline: until
/// Continue nothing exists, and leaving the app saves nothing.
/// `.review` (Settings) has Done.
struct DeclarationView: View {
    enum Mode { case firstUse, review }

    let strings: IOSStrings
    let mode: Mode
    var onContinue: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var policy: IdentifiedURL?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: WTSpace.xxl) {
                    OnboardingHeader(symbol: "hand.raised.fill", title: strings.tray("consent.title"))
                    // The declaration itself, in one opaque card.
                    VStack(alignment: .leading, spacing: WTSpace.l) {
                        ForEach(Array(DataDeclaration.paragraphs(strings.tray).enumerated()), id: \.offset) { _, paragraph in
                            let lead = Text(paragraph.lead).bold()
                            Text("\(lead)\(paragraph.lead.isEmpty ? "" : " ")\(paragraph.text)")
                                .font(WTType.body)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .wtCard()
                    if strings.language != "en" {
                        let note = strings.tray("consent.translation")
                        Text(note.isEmpty ? strings("declaration.translationNote") : note)
                            .font(WTType.footer)
                            .foregroundStyle(WTColor.textSecondary)
                    }
                    Button {
                        policy = IdentifiedURL(url: ConsoleLink.marked(DataDeclaration.privacyPolicyURL))
                    } label: {
                        Label(strings.tray("consent.policy"), systemImage: "doc.text")
                    }
                    .buttonStyle(.borderless)
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(WTSpace.xxl)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .bottomActionBar(maxWidth: 640) {
                if mode == .firstUse {
                    PrimaryButton(title: strings("declaration.continue"), identifier: "declarationContinue") { onContinue() }
                }
            }
            .toolbar {
                if mode == .review {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(strings("common.done")) { dismiss() }
                    }
                }
            }
        }
        .sheet(item: $policy) { item in SafariView(url: item.url).ignoresSafeArea() }
    }
}

/// "Sign in to Wantastic": approve this device in the console (the claim),
/// in an `ASWebAuthenticationSession` sheet; fallbacks when the sheet was
/// closed: open again, Safari, copy the link, or a QR code to approve from
/// another signed-in device.
struct SignInView: View {
    @Bindable var model: AppModel
    @State private var showQR = false
    @State private var copied = false

    private var s: IOSStrings { model.strings }

    var body: some View {
        ScrollView {
            VStack(spacing: WTSpace.xxl) {
                OnboardingHeader(symbol: "network.badge.shield.half.filled", title: s("signin.title"), alignment: .center)
                    .padding(.top, WTSpace.xxl)
                Text(s("signin.subtitle"))
                    .font(.title3)
                    .foregroundStyle(WTColor.textSecondary)
                    .multilineTextAlignment(.center)

                if let error = model.signInError {
                    VStack(alignment: .leading, spacing: WTSpace.s) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(WTColor.danger)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("signInError")
                        WTGetHelpButton(s("help.get"))
                    }
                } else if model.claimKey == nil {
                    ProgressView(s("signin.preparing"))
                } else {
                    PrimaryButton(title: s("signin.browser"), identifier: "signInBrowser") { model.openSignInSheet() }
                    if model.waitingForApproval {
                        waiting
                    }
                    Text(s("signin.noAccount"))
                        .font(WTType.footer)
                        .foregroundStyle(WTColor.textSecondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: 520)
            .padding(WTSpace.xxl)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.prepareSignIn() }
        .sheet(isPresented: $showQR) { qrSheet }
        .sensoryFeedback(.success, trigger: copied)
    }

    private var waiting: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                Text(s("signin.waiting")).font(.headline)
            }
            .accessibilityElement(children: .combine)
            Text(s("signin.waitingBody"))
                .font(WTType.body)
                .foregroundStyle(WTColor.textSecondary)
                .multilineTextAlignment(.center)
            ViewThatFits {
                HStack { fallbackButtons }
                VStack { fallbackButtons }
            }
            .wtSecondaryButton()
        }
        .wtCard()
    }

    @ViewBuilder private var fallbackButtons: some View {
        Button(s("signin.openAgain"), systemImage: "arrow.clockwise") { model.openSignInSheet() }
        Button(s("signin.openSafari"), systemImage: "safari") { model.openClaimInSafari() }
        Button(copied ? s("common.copied") : s("signin.copyLink"), systemImage: "doc.on.doc") {
            if let link = model.claimLinkForSharing {
                Clipboard.copy(link)
                copied.toggle()
            }
        }
        Button(s("signin.showQR"), systemImage: "qrcode") { showQR = true }
    }

    private var qrSheet: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let link = model.claimLinkForSharing {
                    QRCodeView(text: link)
                        .frame(maxWidth: 280, maxHeight: 280)
                        .accessibilityLabel(s("signin.showQR"))
                }
                Text(s("signin.qrBody"))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .navigationTitle(s("signin.qrTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(s("common.done")) { showQR = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// The explainer before iOS's "Add VPN Configurations" alert.
struct VPNPermissionView: View {
    @Bindable var model: AppModel
    let denied: Bool
    @State private var working = false

    private var s: IOSStrings { model.strings }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WTSpace.xxl) {
                OnboardingHeader(symbol: "lock.shield.fill", title: s("vpn.title"))
                    .padding(.top, WTSpace.xxl)
                // The explanatory card: what iOS is about to ask.
                VStack(alignment: .leading, spacing: WTSpace.m) {
                    Text(s("vpn.body"))
                        .font(WTType.body)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(s("vpn.localNetwork"))
                        .font(WTType.body)
                        .foregroundStyle(WTColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .wtCard()
                if denied {
                    Label(s("vpn.denied"), systemImage: "exclamationmark.triangle.fill")
                        .font(WTType.body)
                        .foregroundStyle(WTTint.heroWarn.text)
                        .fixedSize(horizontal: false, vertical: true)
                    WTGetHelpButton(s("help.get"))
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(WTSpace.xxl)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .bottomActionBar {
            PrimaryButton(title: denied ? s("vpn.tryAgain") : s("vpn.continue"), busy: working,
                          identifier: "vpnContinue") {
                working = true
                Task {
                    await model.connectFirst()
                    working = false
                }
            }
        }
    }
}
