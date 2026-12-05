import AuthenticationServices
import CoreImage.CIFilterBuiltins
import SafariServices
import SwiftUI
import UIKit
import WantasticAppModel
import WantasticConsole

/// The pasteboard. Copies plain text: never the bidi marks added for display.
enum Clipboard {
    static func copy(_ text: String) {
        UIPasteboard.general.string = IOSStrings.plain(text)
    }
}

/// An in-app Safari sheet (privacy policy, terms): the app stays where it is.
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .close
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// A URL that can drive `.sheet(item:)`.
struct IdentifiedURL: Identifiable, Equatable {
    let url: URL
    var id: String { url.absoluteString }
}

/// A QR code for text (CoreImage), drawn crisp at any size.
struct QRCodeView: View {
    let text: String

    var body: some View {
        if let image = Self.image(text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(12)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
        } else {
            Image(systemName: "qrcode").font(.largeTitle).foregroundStyle(.secondary)
        }
    }

    static func image(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Runs `ASWebAuthenticationSession` for the claim page (sign-in, Add
/// account). The session shares Safari's cookies (not ephemeral), so a
/// console already signed in there often needs only Approve. The callback is
/// `wantastic://claimed` (the one-sign-in hand-off); until the portal
/// redirects there, the app closes the sheet itself shortly after
/// `claim.wait` returns the configuration (`HandoffFlow`).
@MainActor
final class WebAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    /// Counts sessions, so a delayed close only closes the one it meant.
    private(set) var generation = 0

    /// Whether the sheet started as `generation` is still up.
    func isActive(_ generation: Int) -> Bool {
        session != nil && self.generation == generation
    }

    /// Starts the sheet; completion gets the callback URL, or nil when the
    /// user closed it. A sheet the app cancelled or replaced completes
    /// nothing.
    func start(_ url: URL, completion: @escaping @MainActor (URL?) -> Void) -> Bool {
        cancel()
        generation += 1
        let mine = generation
        let handler: (URL?, Error?) -> Void = { [weak self] url, _ in
            Task { @MainActor in
                guard let self, self.generation == mine, self.session != nil else { return }
                self.session = nil
                completion(url)
            }
        }
        let session: ASWebAuthenticationSession
        if #available(iOS 17.4, *) {
            session = ASWebAuthenticationSession(url: url, callback: .customScheme("wantastic"),
                                                 completionHandler: handler)
        } else {
            session = ASWebAuthenticationSession(url: url, callbackURLScheme: "wantastic", completionHandler: handler)
        }
        session.prefersEphemeralWebBrowserSession = false
        session.presentationContextProvider = self
        self.session = session
        guard session.start() else {
            self.session = nil
            return false
        }
        return true
    }

    func cancel() {
        session?.cancel()
        session = nil
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap(\.windows)
            return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
        }
    }
}

/// A full-width primary button pinned under scrolling content: the
/// screen's one prominent (glass on iOS 26) capsule.
struct PrimaryButton: View {
    let title: String
    var busy = false
    var identifier = "primaryButton"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(.white) }
                Text(title)
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .controlSize(.large)
        .wtProminentButton(tint: WTColor.accent)
        .disabled(busy)
        .accessibilityIdentifier(identifier)
    }
}

extension View {
    /// Pins `bar` under the scrolling content: `safeAreaBar` on iOS 26 (it
    /// rides on the scroll edge effect), a bar-material inset before.
    func bottomActionBar<Bar: View>(maxWidth: CGFloat = 560, @ViewBuilder _ bar: () -> Bar) -> some View {
        modifier(BottomActionBar(maxWidth: maxWidth, bar: bar()))
    }
}

private struct BottomActionBar<Bar: View>: ViewModifier {
    let maxWidth: CGFloat
    let bar: Bar

    func body(content: Content) -> some View {
        let padded = bar
            .frame(maxWidth: maxWidth)
            .padding(.horizontal, WTSpace.xxl)
            .padding(.vertical, WTSpace.m)
            .frame(maxWidth: .infinity)
        if #available(iOS 26.0, *) {
            // Opaque, the screen's own colour: the soft scroll edge cannot
            // blur an opaque card, which would show through around the button.
            content.safeAreaBar(edge: .bottom) {
                padded.background(Color(.systemGroupedBackground).ignoresSafeArea(edges: .bottom))
            }
        } else {
            content.safeAreaInset(edge: .bottom) { padded.background(.bar) }
        }
    }
}

/// An onboarding screen's head: a 96 pt gradient circle, a large title.
struct OnboardingHeader: View {
    let symbol: String
    let title: String
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: WTSpace.l) {
            WTIconCircle(symbol, tint: .exit, size: 96, gradient: true)
            Text(title)
                .font(WTType.screenTitle)
                .multilineTextAlignment(alignment == .center ? .center : .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
    }
}

/// A label/value row whose value can be copied (long press or the menu).
/// `value` is what is copied; `display` (default: the value) is what is
/// shown, e.g. the value in a left-to-right isolate inside Arabic. Text
/// selection is offered only when the two are the same, since selecting
/// would copy the display's bidi marks. An optional leading icon circle.
struct CopyableRow: View {
    let title: String
    let value: String
    var display: String?
    let copyTitle: String
    var monospaced = true
    var icon: (String, WTTint)?

    var body: some View {
        let shown = display ?? value
        LabeledContent {
            let text = Text(shown)
                .font(monospaced ? WTType.rowTitle.monospaced() : WTType.rowTitle)
                .foregroundStyle(WTColor.textSecondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
            if shown == value {
                text.textSelection(.enabled)
            } else {
                text
            }
        } label: {
            RowLabel(title: title, icon: icon)
        }
        .contextMenu {
            Button(copyTitle, systemImage: "doc.on.doc") { Clipboard.copy(value) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: copyTitle) { Clipboard.copy(value) }
    }
}

/// A row title with an optional leading icon circle.
struct RowLabel: View {
    let title: String
    var icon: (String, WTTint)?

    var body: some View {
        HStack(spacing: WTSpace.m) {
            if let icon { WTIconCircle(icon.0, tint: icon.1) }
            Text(title).font(WTType.rowTitle).foregroundStyle(.primary)
        }
    }
}

/// The system share sheet (Home › More › Share diagnostics).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
