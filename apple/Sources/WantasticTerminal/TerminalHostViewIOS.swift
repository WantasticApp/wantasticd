#if os(iOS)
import SwiftTerm
import SwiftUI
import UIKit
import WantasticDevicePages

/// SwiftTerm's UIKit terminal bound to one session (MAC_MAIN_WINDOW.md
/// section 7.4): output is fed in, keystrokes and resizes go out, with the
/// app's own accessory key row above the keyboard. The grid is never
/// mirrored, also in Arabic.
public struct TerminalHostView: UIViewRepresentable {
    let model: TerminalSessionModel
    let fontSize: CGFloat
    let strings: DeviceStrings
    /// A paste of more than 5 lines: ask, then call the closure to paste.
    let confirmPaste: (Int, @escaping () -> Void) -> Void
    /// ⌘+ / ⌘− / ⌘0 from a hardware keyboard (+1, −1, 0 = default).
    let changeFont: (Int) -> Void

    public init(model: TerminalSessionModel, fontSize: CGFloat, strings: DeviceStrings,
                confirmPaste: @escaping (Int, @escaping () -> Void) -> Void,
                changeFont: @escaping (Int) -> Void) {
        self.model = model
        self.fontSize = fontSize
        self.strings = strings
        self.confirmPaste = confirmPaste
        self.changeFont = changeFont
    }

    public func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    public func makeUIView(context: Context) -> WantasticTerminalView {
        let view = WantasticTerminalView(frame: CGRect(x: 0, y: 0, width: 375, height: 400),
                                         font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        view.terminalDelegate = context.coordinator
        view.semanticContentAttribute = .forceLeftToRight
        view.accessibilityIdentifier = "terminal-view"
        view.applyWantasticColors()
        view.confirmPaste = confirmPaste
        view.changeFont = changeFont
        view.installKeyRow(strings: strings)
        context.coordinator.view = view
        model.onOutput = { [weak view] bytes in view?.feed(byteArray: bytes[...]) }
        return view
    }

    public func updateUIView(_ view: WantasticTerminalView, context: Context) {
        view.confirmPaste = confirmPaste
        view.changeFont = changeFont
        // The keyboard comes up as soon as the session connects.
        if model.state == .connected, !context.coordinator.focused {
            context.coordinator.focused = true
            DispatchQueue.main.async { _ = view.becomeFirstResponder() }
        } else if model.state != .connected, context.coordinator.focused {
            context.coordinator.focused = false
            DispatchQueue.main.async { _ = view.resignFirstResponder() }
        }
        if view.font.pointSize != fontSize {
            view.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
    }

    public static func dismantleUIView(_ view: WantasticTerminalView, coordinator: Coordinator) {
        coordinator.model.onOutput = nil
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
            // Debounced (100 ms): the keyboard's animation sends one window-change.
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
            if let url = URL(string: link), ["http", "https"].contains(url.scheme ?? "") { UIApplication.shared.open(url) }
        }

        public func bell(source: TerminalView) {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }

        public func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) { UIPasteboard.general.string = text }
        }

        public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// The terminal view with the app's colours, the key row, a confirm before
/// a large paste, and hardware-keyboard shortcuts.
public final class WantasticTerminalView: TerminalView {
    var confirmPaste: ((Int, @escaping () -> Void) -> Void)?
    var changeFont: ((Int) -> Void)?

    func applyWantasticColors() {
        nativeBackgroundColor = .systemBackground
        nativeForegroundColor = .label
        caretColor = .tintColor
        // The system's own suggestions bar would sit above the key row.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    func installKeyRow(strings: DeviceStrings) {
        inputAccessoryView = TerminalKeyRow(terminal: self, strings: strings)
    }

    @objc public override func paste(_ sender: Any?) {
        let text = UIPasteboard.general.string ?? ""
        if let lines = TerminalKeys.pasteNeedsConfirmation(text), let confirmPaste {
            confirmPaste(lines) { [weak self] in self?.pasteNow() }
            return
        }
        super.paste(sender)
    }

    private func pasteNow() {
        super.paste(nil)
    }

    /// ⌘K: clears the scrollback.
    public func clearScrollback() {
        getTerminal().resetToInitialState()
        feed(text: "")
    }

    public override var keyCommands: [UIKeyCommand]? {
        let clear = UIKeyCommand(input: "k", modifierFlags: .command, action: #selector(clearCommand))
        let bigger = UIKeyCommand(input: "+", modifierFlags: .command, action: #selector(biggerCommand))
        let biggerEq = UIKeyCommand(input: "=", modifierFlags: .command, action: #selector(biggerCommand))
        let smaller = UIKeyCommand(input: "-", modifierFlags: .command, action: #selector(smallerCommand))
        let reset = UIKeyCommand(input: "0", modifierFlags: .command, action: #selector(resetCommand))
        return [clear, bigger, biggerEq, smaller, reset]
    }

    @objc private func clearCommand() { clearScrollback() }
    @objc private func biggerCommand() { changeFont?(1) }
    @objc private func smallerCommand() { changeFont?(-1) }
    @objc private func resetCommand() { changeFont?(0) }
}

/// The accessory key row above the keyboard (section 7.4): 44 pt keys,
/// glass on iOS 26, a sticky Ctrl that releases after the next key.
final class TerminalKeyRow: UIInputView {
    private weak var terminal: WantasticTerminalView?
    private var ctrlButton: UIButton?
    private var repeatTimer: Timer?
    private let strings: DeviceStrings
    private static let controlResetName = Notification.Name("SwiftTerm.TerminalView.controlModifierReset")

    init(terminal: WantasticTerminalView, strings: DeviceStrings) {
        self.terminal = terminal
        self.strings = strings
        super.init(frame: CGRect(x: 0, y: 0, width: 375, height: 56), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        translatesAutoresizingMaskIntoConstraints = false
        semanticContentAttribute = .forceLeftToRight
        build()
        NotificationCenter.default.addObserver(self, selector: #selector(controlReset),
                                               name: Self.controlResetName, object: terminal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 56) }

    private func build() {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.semanticContentAttribute = .forceLeftToRight
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.semanticContentAttribute = .forceLeftToRight
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 44),
        ])
        for key in TerminalKeys.accessoryRow {
            let button = makeButton(key)
            if key == .ctrl { ctrlButton = button }
            stack.addArrangedSubview(button)
            if key == .tab || key == .right || key == .dash {
                let gap = UIView()
                gap.widthAnchor.constraint(equalToConstant: 6).isActive = true
                stack.addArrangedSubview(gap)
            }
        }
    }

    private func makeButton(_ key: TerminalKey) -> UIButton {
        var config: UIButton.Configuration
        if #available(iOS 26.0, *) {
            config = .glass()
        } else {
            config = .gray()
        }
        if let text = key.face.text {
            var title = AttributedString(text)
            title.font = .monospacedSystemFont(ofSize: 16, weight: .medium)
            config.attributedTitle = title
        }
        if let symbol = key.face.symbol {
            config.image = UIImage(systemName: symbol,
                                   withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        }
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config)
        button.accessibilityLabel = strings(key.labelKey)
        button.accessibilityIdentifier = "key-\(key.rawValue)"
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        if key == .ctrl {
            button.configurationUpdateHandler = { b in
                var c = b.configuration
                c?.baseForegroundColor = b.isSelected ? .systemBackground : .label
                c?.background.backgroundColor = b.isSelected ? .tintColor : nil
                b.configuration = c
            }
            button.accessibilityTraits.insert(.button)
        }
        button.addAction(UIAction { [weak self] _ in self?.tapped(key) }, for: .primaryActionTriggered)
        if key.repeats {
            button.addAction(UIAction { [weak self] _ in self?.startRepeat(key) }, for: .touchDown)
            for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
                button.addAction(UIAction { [weak self] _ in self?.stopRepeat() }, for: event)
            }
        }
        return button
    }

    private func tapped(_ key: TerminalKey) {
        guard let terminal else { return }
        UIDevice.current.playInputClick()
        switch key {
        case .ctrl:
            terminal.controlModifier.toggle()
            updateCtrl()
        case .paste:
            terminal.paste(nil)
        default:
            // Arrows already went out on touch-down (and repeat while held).
            if key.repeats { return }
            let control = terminal.controlModifier
            if let bytes = TerminalKeys.bytes(key, applicationCursor: terminal.getTerminal().applicationCursor,
                                              control: control) {
                terminal.send(bytes)
            }
            if control {
                terminal.controlModifier = false
                updateCtrl()
            }
        }
    }

    private func sendArrow(_ key: TerminalKey) {
        guard let terminal,
              let bytes = TerminalKeys.bytes(key, applicationCursor: terminal.getTerminal().applicationCursor) else { return }
        terminal.send(bytes)
    }

    private func startRepeat(_ key: TerminalKey) {
        sendArrow(key)
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.sendArrow(key) }
                }
            }
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    @objc private func controlReset() { updateCtrl() }

    private func updateCtrl() {
        let on = terminal?.controlModifier ?? false
        ctrlButton?.isSelected = on
        ctrlButton?.accessibilityValue = on ? strings("common.on") : strings("common.off")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { stopRepeat() }
    }
}
#endif
