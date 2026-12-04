import AuthenticationServices
import CoreImage.CIFilterBuiltins
import SafariServices
import SwiftUI
import UIKit
import WantasticAppModel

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

/// A full-width primary button pinned under scrolling content.
struct PrimaryButton: View {
    let title: String
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(.white) }
                Text(title).frame(maxWidth: .infinity)
            }
            .font(.headline)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(busy)
    }
}

/// A label/value row whose value can be copied (long press or the menu).
/// `value` is what is copied; `display` (default: the value) is what is
/// shown, e.g. the value in a left-to-right isolate inside Arabic. Text
/// selection is offered only when the two are the same, since selecting
/// would copy the display's bidi marks.
struct CopyableRow: View {
    let title: String
    let value: String
    var display: String?
    let copyTitle: String
    var monospaced = true

    var body: some View {
        let shown = display ?? value
        LabeledContent(title) {
            let text = Text(shown)
                .font(monospaced ? .callout.monospaced() : .callout)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.trailing)
            if shown == value {
                text.textSelection(.enabled)
            } else {
                text
            }
        }
        .font(.callout)
        .contextMenu {
            Button(copyTitle, systemImage: "doc.on.doc") { Clipboard.copy(value) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: copyTitle) { Clipboard.copy(value) }
    }
}
