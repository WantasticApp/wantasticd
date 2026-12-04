import AppKit
import SwiftUI
import WantasticDirectKit

/// "Wantastic is moving to the new app" (docs/macos-native-migration.md
/// 2.4 step 3): what will happen, what the user must approve, and the
/// progress. The app shows only this window, no menu-bar item, until the
/// move is done.
@MainActor
final class MigrationModel: ObservableObject {
    enum Phase: Equatable {
        case intro
        case working(String)
        case needsApproval
        case rebootRequired
        case failed(String)
        case finished
    }

    @Published var phase: Phase = .intro
    var run: () -> Void = {}
    var later: () -> Void = {}
}

struct MigrationView: View {
    @ObservedObject var model: MigrationModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Wantastic is moving to the new app").font(.title2).bold()
            Text("This Mac keeps its name, its accounts and its place in your network. The background service it used until now is removed once the app has taken over.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Label("Allow the Wantastic network extension in System Settings (an administrator is needed).", systemImage: "1.circle")
                Label("Allow Wantastic to add a VPN configuration.", systemImage: "2.circle")
                Label("Wantastic reconnects; the connection drops for a few seconds.", systemImage: "3.circle")
            }
            .font(.callout)
            Divider()
            status
            HStack {
                Spacer()
                switch model.phase {
                case .working:
                    ProgressView().controlSize(.small)
                case .finished:
                    EmptyView()
                default:
                    Button("Not now") { model.later() }
                    Button(model.phase == .intro ? "Continue" : "Try again") { model.run() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    @ViewBuilder private var status: some View {
        switch model.phase {
        case .intro:
            Text("Your connection stays up until the new app is ready.").foregroundStyle(.secondary)
        case .working(let step):
            Text(step).foregroundStyle(.secondary)
        case .needsApproval:
            Text("Open System Settings › General › Login Items & Extensions › Network Extensions and turn Wantastic on, then choose Try again. If you are not an administrator, ask one to approve it.")
                .fixedSize(horizontal: false, vertical: true)
        case .rebootRequired:
            Text("Restart this Mac to finish. Wantastic stays connected until then.")
        case .failed(let why):
            Text("The move did not finish, and nothing changed: the background service still connects this Mac. \(why)")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .finished:
            Text("Done. Wantastic now runs from the menu bar.")
        }
    }
}

@MainActor
final class MigrationWindowController {
    private var window: NSWindow?
    let model = MigrationModel()

    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: MigrationView(model: model)))
            w.title = "Wantastic"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
        window = nil
    }
}
