import SwiftUI
import WantasticAppModel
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
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(strings.tray("consent.title"))
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(DataDeclaration.paragraphs(strings.tray).enumerated()), id: \.offset) { _, paragraph in
                        (Text(paragraph.lead).bold() + Text(paragraph.lead.isEmpty ? "" : " ") + Text(paragraph.text))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if strings.language != "en" {
                        let note = strings.tray("consent.translation")
                        Text(note.isEmpty ? strings("declaration.translationNote") : note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        policy = IdentifiedURL(url: ConsoleLink.marked(DataDeclaration.privacyPolicyURL))
                    } label: {
                        Label(strings.tray("consent.policy"), systemImage: "doc.text")
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom) {
                if mode == .firstUse {
                    PrimaryButton(title: strings("declaration.continue")) { onContinue() }
                        .frame(maxWidth: 640)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .background(.bar)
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
            VStack(spacing: 20) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                    .padding(.top, 24)
                Text(s("signin.title"))
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text(s("signin.subtitle"))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let error = model.signInError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else if model.claimKey == nil {
                    ProgressView(s("signin.preparing"))
                } else {
                    PrimaryButton(title: s("signin.browser")) { model.openSignInSheet() }
                    if model.waitingForApproval {
                        waiting
                    }
                    Text(s("signin.noAccount"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: 520)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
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
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ViewThatFits {
                HStack { fallbackButtons }
                VStack { fallbackButtons }
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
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
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                    .padding(.top, 24)
                Text(s("vpn.title"))
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(s("vpn.body"))
                    .fixedSize(horizontal: false, vertical: true)
                Text(s("vpn.localNetwork"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if denied {
                    Label(s("vpn.denied"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            PrimaryButton(title: denied ? s("vpn.tryAgain") : s("vpn.continue"), busy: working) {
                working = true
                Task {
                    await model.connectFirst()
                    working = false
                }
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }
}
