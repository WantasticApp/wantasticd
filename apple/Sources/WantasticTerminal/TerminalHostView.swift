#if os(macOS)
import AppKit
import SwiftTerm
import SwiftUI

/// SwiftTerm's AppKit terminal, bound to one session (section 7.3): output
/// is fed in, keystrokes and resizes go out. The grid is never mirrored,
/// also in Arabic.
public struct TerminalHostView: NSViewRepresentable {
    let model: TerminalSessionModel
    let fontSize: CGFloat
    let optionAsMeta: Bool

    public init(model: TerminalSessionModel, fontSize: CGFloat = 13, optionAsMeta: Bool = false) {
        self.model = model
        self.fontSize = fontSize
        self.optionAsMeta = optionAsMeta
    }

    public func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    public func makeNSView(context: Context) -> WantasticTerminalView {
        let view = WantasticTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 420),
                                         font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        view.terminalDelegate = context.coordinator
        view.userInterfaceLayoutDirection = .leftToRight
        view.optionAsMetaKey = optionAsMeta
        view.setAccessibilityIdentifier("terminal-view")
        view.applyWantasticColors()
        context.coordinator.view = view
        model.onOutput = { [weak view] bytes in view?.feed(byteArray: bytes[...]) }
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    public func updateNSView(_ view: WantasticTerminalView, context: Context) {
        // Keystrokes go to the terminal as soon as the session connects
        // (the connect form had the focus until then).
        if model.state == .connected, !context.coordinator.focused {
            context.coordinator.focused = true
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        } else if model.state != .connected {
            context.coordinator.focused = false
        }
        if view.font.pointSize != fontSize {
            view.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        view.optionAsMetaKey = optionAsMeta
    }

    @MainActor
    public final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate {
        let model: TerminalSessionModel
        weak var view: WantasticTerminalView?
        var focused = false
        private var resizeTask: Task<Void, Never>?

        init(model: TerminalSessionModel) {
            self.model = model
        }

        public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            // Debounced (100 ms) so a live resize sends one window-change.
            resizeTask?.cancel()
            resizeTask = Task { [model] in
                try? await Task.sleep(for: .milliseconds(100))
                if !Task.isCancelled { model.resize(columns: newCols, rows: newRows) }
            }
        }

        public func setTerminalTitle(source: TerminalView, title: String) {}
        public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        public func send(source: TerminalView, data: ArraySlice<UInt8>) {
            model.send(Array(data))
        }

        public func scrolled(source: TerminalView, position: Double) {}
        public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link), ["http", "https"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        }
        public func bell(source: TerminalView) { NSSound.beep() }

        public func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }

        public func clipboardRead(source: TerminalView) -> Data? { nil }
        public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// The terminal view with the app's colours and a confirm before a large paste.
public final class WantasticTerminalView: TerminalView {
    /// Asks before a paste of more than 5 lines (section 7.3); true = paste.
    public var confirmPaste: ((Int) -> Bool)?

    func applyWantasticColors() {
        nativeBackgroundColor = NSColor.textBackgroundColor
        nativeForegroundColor = NSColor.textColor
        caretColor = NSColor.controlAccentColor
    }

    public override func paste(_ sender: Any) {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        if lines > 5, let confirmPaste, !confirmPaste(lines) { return }
        super.paste(sender)
    }

    /// ⌘K: clears the scrollback.
    public func clearScrollback() {
        getTerminal().resetToInitialState()
        feed(text: "")
    }
}
#endif
