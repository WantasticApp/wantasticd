import SwiftUI
import WantasticAppModel
import WantasticConsole

/// Wantastic for iPhone and iPad (ios/APP_PLAN.md): four tabs over the same
/// Go core as the Mac, which runs in the packet tunnel extension.
@main
struct WantasticApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .modifier(MotionEnvironment())
                // Dynamic Type capped at the system default size, and the
                // density metrics from the window's size (DesignScale).
                .appDesignScale()
                .environment(\.layoutDirection, model.strings.isRightToLeft ? .rightToLeft : .leftToRight)
                .environment(\.locale, Locale(identifier: model.strings.language))
                .task { await model.start() }
                .onChange(of: scenePhase) { _, phase in model.scenePhaseChanged(active: phase == .active) }
                .onOpenURL { url in model.handleDeepLink(url) }
        }
    }
}

/// The declaration covers everything until it is accepted; then sign-in and
/// the VPN explainer; then the tabs.
struct RootView: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            switch model.onboarding {
            case .declaration:
                // Nothing behind the cover: nothing may run yet.
                Color(.systemBackground).ignoresSafeArea()
            case .signIn:
                NavigationStack { SignInView(model: model) }
            case .vpnPermission(denied: false):
                NavigationStack { VPNPermissionView(model: model, denied: false) }
            case .vpnPermission(denied: true), .ready:
                // Declined: the tabs stay usable (Console and Settings carry
                // account deletion); Home's "Allow" banner asks again.
                MainTabs(model: model)
            }
        }
        .fullScreenCover(isPresented: Binding(get: { !model.declarationAccepted }, set: { _ in })) {
            DeclarationView(strings: model.strings, mode: .firstUse) { model.acceptDeclaration() }
                .interactiveDismissDisabled()
        }
        .alert(model.errorMessage ?? "", isPresented: Binding(get: { model.errorMessage != nil },
                                                              set: { if !$0 { model.errorMessage = nil } })) {
            Button(model.strings("common.close"), role: .cancel) {}
        }
    }
}

struct MainTabs: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.selectedTab) {
            NavigationStack { HomeView(model: model) }
                .tabItem { Label(model.strings("tab.home"), systemImage: "house.fill") }
                .tag(AppModel.Tab.home)
            PeersTab(model: model)
                .tabItem { Label(model.strings("tab.peers"), systemImage: "point.3.connected.trianglepath.dotted") }
                .tag(AppModel.Tab.peers)
            Group {
                if let console = model.console { ConsoleTabRoot(session: console) }
            }
                .tabItem { Label(model.strings("tab.console"), systemImage: "rectangle.3.group") }
                .tag(AppModel.Tab.console)
            NavigationStack { SettingsView(model: model) }
                .tabItem { Label(model.strings("tab.settings"), systemImage: "gearshape") }
                .tag(AppModel.Tab.settings)
        }
        .modifier(SidebarAdaptable())
        // Every result haptic the model asks for (connect failed, exit node
        // chosen, a switch applied, ping all done); System Haptics off
        // silences them.
        .sensoryFeedback(trigger: model.haptic) { _, pulse in pulse.haptic?.sensory }
    }
}

/// iPad: a sidebar in regular width on iOS 18 and later; plain tabs before.
private struct SidebarAdaptable: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.tabViewStyle(.sidebarAdaptable)
        } else {
            content
        }
    }
}

extension AppModel {
    /// `wantastic://home`, `wantastic://peers`, `wantastic://console/account`,
    /// `wantastic://settings` (registered now for widgets and Shortcuts
    /// later), and `wantastic://claimed` (the one-sign-in hand-off).
    func handleDeepLink(_ url: URL) {
        guard url.scheme == "wantastic", declarationAccepted else { return }
        // The hand-off's return when the claim was approved in Safari
        // ("Open in Safari") rather than in the sign-in sheet.
        if url.host == ConsoleHandoff.callbackHost {
            handoffReturned(url)
            return
        }
        guard onboarding == .ready else { return }
        switch url.host {
        case "home": selectedTab = .home
        case "peers": selectedTab = .peers
        case "console":
            if url.path == "/account" { consoleSession().requestedSection = .account }
            selectedTab = .console
        case "settings": selectedTab = .settings
        default: break
        }
    }
}
