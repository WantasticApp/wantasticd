import SwiftUI
import WantasticAppModel
import WantasticConsole
import WantasticControl

/// Home's search (ios/UI_REDESIGN.md section 4.4): this tunnel's peers and,
/// when the console is signed in, the account's devices. Nothing is stored.
struct SearchSheet: View {
    @Bindable var model: AppModel
    @State private var query = ""
    @State private var focused = true
    @State private var devicesFound = 0
    @State private var devicesLoading = true
    @Environment(\.dismiss) private var dismiss

    private var s: IOSStrings { model.strings }

    var body: some View {
        let peers = HomeSearch.peers(model.controller.status?.peers ?? [], query: query)
        let console = model.console?.phase == .signedIn ? model.console : nil
        let empty = query.trimmingCharacters(in: .whitespaces).isEmpty
        NavigationStack {
            List {
                if empty {
                    Section(s("search.peers")) { hint }
                    if console != nil { Section(s("search.devices")) { hint } }
                } else {
                    if !peers.isEmpty {
                        Section(s("search.peers")) {
                            ForEach(peers, id: \.publicKey) { peer in
                                Button {
                                    dismiss()
                                    model.openPeer(peer.publicKey)
                                } label: {
                                    PeerRow(peer: peer, ping: model.pingResults[peer.assignedIP], strings: s,
                                            idle: !PeerList.isActive(peer, now: Date()))
                                }
                                .buttonStyle(.plain)
                                .denseRow()
                            }
                        }
                    }
                    if let console {
                        ConsoleDeviceSearchSection(session: console, query: query, title: s("search.devices"),
                                                   found: $devicesFound, loading: $devicesLoading) { id in
                            dismiss()
                            model.openConsoleDevice(id)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .denseList()
            .overlay {
                // Not while the account's devices still load (no flash of
                // "No Results" before they arrive).
                if !empty && peers.isEmpty && devicesFound == 0 && (console == nil || !devicesLoading) {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle(s("search.title"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, isPresented: $focused,
                        placement: .navigationBarDrawer(displayMode: .always), prompt: s("search.prompt"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label(s("common.close"), systemImage: "xmark") }
                        .accessibilityIdentifier("searchClose")
                }
            }
        }
        .presentationDetents([.large])
        // Ending the search (its close button) closes the sheet: there is
        // nothing here without it.
        .onChange(of: focused) { _, active in if !active { dismiss() } }
    }

    private var hint: some View {
        Text(s("search.hint")).font(WTType.body).foregroundStyle(WTColor.textSecondary)
    }
}
