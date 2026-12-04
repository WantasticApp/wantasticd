// AppKit: the Mac's menu-bar tray only. The pure parts of this module
// (derivations, strings, data declaration) also build for iOS.
#if os(macOS)
import AppKit

// The menu's drawn rows, ported from the Objective-C half of the Go tray
// (pkg/runner/tray_menu_darwin_native.go, WTKeepOpenView): rows that stay
// open on click, on/off switches, live values that redraw only themselves,
// the primary control card and the bins on account rows.

/// Rows with a view do not get AppKit's own drawing, so these follow the
/// system menu: selection inset and corner radius, title column, row height.
enum RowMetrics {
    static let rowHeight: CGFloat = 24
    static let selInset: CGFloat = 5
    static let selRadius: CGFloat = 4
    static let stateX: CGFloat = 13
    static let titleX: CGFloat = 30.5
    static let rootInset: CGFloat = 14
    static let rootIconSize: CGFloat = 11
    static let rootTitleX: CGFloat = 31
    static let heroSwitchW: CGFloat = 54
    static let heroSwitchH: CGFloat = 24
    static let titleRight: CGFloat = 14
    static let switchW: CGFloat = 26
    static let switchH: CGFloat = 15
    /// The bin on removable rows, and the strip at the right edge that hits it.
    static let trashSize: CGFloat = 13
    static let trashHit: CGFloat = 28
    static let rootMaxWidth: CGFloat = 328
    /// The sign-in card: the QR's white backing, its corner and the space
    /// around it.
    static let qrPad: CGFloat = 10
    static let qrRadius: CGFloat = 10
    static let cardTop: CGFloat = 10
    static let cardGap: CGFloat = 10
    static let cardTitleH: CGFloat = 18
    static let cardSubtitleH: CGFloat = 16
    static let cardBottom: CGFloat = 8
}

/// How a root row is drawn: the primary control card, the ping result, and
/// the compact address, latency and traffic details.
enum RowStyle: Int {
    case plain = 0
    case hero = 1
    case pingResult = 2
    case address = 3
    case latency = 4
    case traffic = 5
    /// Signed out: the login QR code on a white card, `text` as its title and
    /// `statusText` as its subtitle, centred. Never highlighted.
    case signIn = 6
}

/// An SF Symbol rendered in a colour, as a non-template image: AppKit applies
/// its own tint to template images in the menu's state column.
@MainActor
func menuSymbol(_ name: String, size: CGFloat, tint: NSColor, weight: NSFont.Weight = .medium) -> NSImage? {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
          let symbol = base.withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return nil }
    return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        symbol.draw(in: rect)
        tint.setFill()
        rect.fill(using: .sourceAtop)
        return true
    }
}

/// Stands in for a menu item's own drawing so a click runs the item's action
/// and the menu stays open: an ordinary NSMenuItem always closes its menu.
/// The row shows `text`, never the item's title: changing a title makes
/// AppKit re-lay out the whole open menu (the flicker); changing `text` only
/// redraws this view. Enabled, highlighted and the action come from the item.
@MainActor
final class TrayRowView: NSView {
    var text = "" { didSet { if text != oldValue { sync() } } }
    var tip: String? { didSet { if tip != oldValue { sync() } } }
    /// Checked (a switch or a checkmark).
    var checked = false { didSet { if checked != oldValue { sync() } } }
    /// Draws the checked state as a switch at the right edge instead of a
    /// checkmark.
    var isSwitch = false
    /// A bin at the right edge whose click calls `onTrash` instead of the
    /// item's action.
    var trash: TrashMode = .hidden { didSet { if trash != oldValue { sync() } } }
    var onTrash: (() -> Void)?
    /// Drawn image-size above the title (a QR code): an NSMenuItem image
    /// would push every title in the menu to the right of it.
    var image: NSImage? { didSet { sync() } }
    /// Draws digits at a fixed width so live values do not jiggle.
    var tabular = false
    /// Keeps the item's state on, never drawn, so the menu always reserves
    /// its checkmark column and these rows line up with native ones whatever
    /// the switches show.
    var reserveState = false
    /// Sized for the widest text the row will show, so live values never
    /// widen the menu.
    var minWidth: CGFloat = 0
    var style: RowStyle = .plain
    /// The primary card's status line and its colour.
    var statusText = "" { didSet { if statusText != oldValue { sync() } } }
    var statusTone: TrayTone = .neutral { didSet { if statusTone != oldValue { sync() } } }
    /// A symbol drawn in the root menu's icon column.
    var leadingSymbol: String? { didSet { sync() } }
    /// The primary card draws its connect switch (hidden while signed out).
    var showsToggle = true { didSet { if showsToggle != oldValue { sync() } } }
    /// Mirrors the drawn layout for a right-to-left menu.
    var rightToLeft = false { didSet { if rightToLeft != oldValue { sync() } } }
    /// The status item's menu; root rows span its whole width.
    weak var rootMenu: NSMenu?

    private var drawn: String?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: RowMetrics.rowHeight))
        autoresizingMask = .width
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The menu decides which row is highlighted (isHighlighted): own hover
    // tracking misses the exit when the pointer passes quickly and leaves a
    // row stuck blue.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard let item = enclosingMenuItem else { return }
        if trash != .hidden {
            let p = convert(event.locationInWindow, from: nil)
            if p.x >= bounds.width - RowMetrics.trashHit {
                onTrash?()
                return
            }
        }
        guard item.isEnabled, let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    private var isRoot: Bool { enclosingMenuItem?.menu != nil && enclosingMenuItem?.menu === rootMenu }

    var titleFont: NSFont {
        let f = enclosingMenuItem?.menu?.font ?? NSFont.menuFont(ofSize: 0)
        if tabular && !isRoot { return .monospacedDigitSystemFont(ofSize: f.pointSize, weight: .regular) }
        return f
    }

    /// Sizes the row for the widest of templates (and its current text).
    func reserveWidth(for templates: [String]) {
        let font = titleFont
        let w = (templates + [text]).map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        let extra = RowMetrics.titleX + RowMetrics.titleRight + (isSwitch ? RowMetrics.switchW + 12 : 0)
        minWidth = w > 0 ? w + extra : 0
        drawn = nil
        sync()
    }

    /// The width this row needs for what it shows now.
    private var naturalWidth: CGFloat {
        var w = ceil((text as NSString).size(withAttributes: [.font: titleFont]).width) + RowMetrics.titleX
            + RowMetrics.titleRight
        w = max(w, minWidth)
        if style != .plain { return RowMetrics.rootMaxWidth }
        if isSwitch { w += RowMetrics.switchW + 12 }
        if trash != .hidden { w += RowMetrics.trashHit }
        if let image { w = max(w, image.size.width + RowMetrics.titleX + RowMetrics.titleRight) }
        // Root action rows span the card's width, so a short title never
        // leaves its hover and click area narrower than the menu.
        return isRoot ? RowMetrics.rootMaxWidth : w
    }

    /// Gives the row back its natural width. Rows stretch to the menu's width
    /// and sync only ever grows them, so one long text used to keep the whole
    /// menu wide; fitting every row as the menu opens lets AppKit size it to
    /// today's widest.
    func fitWidth() {
        let w = naturalWidth
        if w != frame.width { setFrameSize(NSSize(width: w, height: frame.height)) }
    }

    /// Redraws when anything shown changed since the last draw.
    func sync() {
        guard let item = enclosingMenuItem else { return }
        if reserveState && item.state != .on { item.state = .on }
        let key = "\(text)|\(item.isEnabled)|\(checked)|\(item.isHighlighted)|\(image.map { ObjectIdentifier($0).hashValue } ?? 0)|"
            + "\(trash.rawValue)|\(style.rawValue)|\(statusText)|\(statusTone.rawValue)|\(leadingSymbol ?? "")|\(tip ?? "")"
            + "|\(showsToggle)|\(rightToLeft)"
        guard key != drawn else { return }
        drawn = key
        toolTip = tip ?? item.toolTip
        if style == .hero {
            setAccessibilityRole(.button)
            setAccessibilityLabel(showsToggle ? "Wantastic, \(statusText), \(text)" : "Wantastic, \(statusText)")
        } else if style == .signIn {
            setAccessibilityRole(.image)
            setAccessibilityLabel("\(text), \(statusText)")
        } else {
            setAccessibilityLabel(text)
        }
        let w = naturalWidth
        var h: CGFloat
        switch style {
        case .hero: h = 56
        case .address, .latency, .traffic: h = 30
        case .signIn: h = Self.signInHeight
        default: h = RowMetrics.rowHeight
        }
        if let image, style != .signIn { h += image.size.height + 8 }
        if w > frame.width || h != frame.height { setFrameSize(NSSize(width: max(w, frame.width), height: h)) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item = enclosingMenuItem else { return }
        if style != .plain {
            drawCardRow(item)
            return
        }
        let enabled = item.isEnabled
        let selected = enabled && item.isHighlighted
        if selected {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: RowMetrics.selInset, dy: 0),
                         xRadius: RowMetrics.selRadius, yRadius: RowMetrics.selRadius).fill()
        }
        let color: NSColor = !enabled ? .disabledControlTextColor : selected ? .selectedMenuItemTextColor : .labelColor
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: color, .paragraphStyle: para]
        let h = ("Ag" as NSString).size(withAttributes: attrs).height
        // The title sits in the bottom row; an image fills the space above it.
        let y = floor((RowMetrics.rowHeight - h) / 2)
        if let image {
            image.draw(in: NSRect(x: RowMetrics.titleX, y: RowMetrics.rowHeight, width: image.size.width,
                                  height: image.size.height))
        }
        if let symbol = leadingSymbol, !symbol.isEmpty {
            let tint: NSColor = selected ? .selectedMenuItemTextColor : color
            let size = RowMetrics.rootIconSize
            menuSymbol(symbol, size: size, tint: tint)?.draw(
                in: NSRect(x: RowMetrics.rootInset, y: floor((RowMetrics.rowHeight - size) / 2), width: size, height: size))
        }
        var right = RowMetrics.titleRight
        if isSwitch {
            let track = NSRect(x: bounds.width - RowMetrics.titleRight - RowMetrics.switchW,
                               y: floor((RowMetrics.rowHeight - RowMetrics.switchH) / 2),
                               width: RowMetrics.switchW, height: RowMetrics.switchH)
            var fill: NSColor = checked ? (selected ? .white : .controlAccentColor) : NSColor.labelColor.withAlphaComponent(0.18)
            if !enabled { fill = fill.withAlphaComponent(0.4) }
            fill.setFill()
            NSBezierPath(roundedRect: track, xRadius: RowMetrics.switchH / 2, yRadius: RowMetrics.switchH / 2).fill()
            let knob = RowMetrics.switchH - 3
            let k = NSRect(x: checked ? track.maxX - knob - 1.5 : track.minX + 1.5, y: track.minY + 1.5,
                           width: knob, height: knob)
            (checked && selected ? NSColor.controlAccentColor : NSColor.white).setFill()
            NSBezierPath(ovalIn: k).fill()
            right += RowMetrics.switchW + 12
        } else if checked && !reserveState {
            ("✓" as NSString).draw(at: NSPoint(x: RowMetrics.stateX, y: y), withAttributes: attrs)
        }
        if trash != .hidden {
            let armed = trash == .armed
            let tint: NSColor = armed ? .systemRed : selected ? .selectedMenuItemTextColor : .secondaryLabelColor
            let config = NSImage.SymbolConfiguration(pointSize: RowMetrics.trashSize, weight: .regular)
                .applying(.init(hierarchicalColor: tint))
            if let bin = NSImage(systemSymbolName: armed ? "trash.fill" : "trash", accessibilityDescription: "Remove")?
                .withSymbolConfiguration(config) {
                let sz = bin.size
                bin.draw(in: NSRect(x: bounds.width - RowMetrics.titleRight - sz.width,
                                    y: floor((RowMetrics.rowHeight - sz.height) / 2), width: sz.width, height: sz.height))
            }
            right += RowMetrics.trashSize + 10 // the title never runs under the bin
        }
        let titleX = isRoot ? (leadingSymbol?.isEmpty == false ? RowMetrics.rootTitleX : RowMetrics.rootInset)
            : RowMetrics.titleX
        (text as NSString).draw(in: NSRect(x: titleX, y: y, width: bounds.width - titleX - right, height: h),
                                withAttributes: attrs)
    }

    /// The root rows use the same content hierarchy as macOS's Wi-Fi
    /// control: a large title and switch, then quiet status and spacious
    /// detail rows.
    private func drawCardRow(_ item: NSMenuItem) {
        if style == .signIn {
            drawSignInCard()
            return
        }
        let selected = item.isEnabled && item.isHighlighted
        if selected {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 9, yRadius: 9).fill()
        }
        let primary = NSColor.labelColor
        let secondary = NSColor.secondaryLabelColor
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let inset = RowMetrics.rootInset
        switch style {
        case .hero:
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: primary]
            let statusColor: NSColor
            switch statusTone {
            case .connected: statusColor = .systemGreen
            case .disconnected: statusColor = .systemRed
            case .progress: statusColor = .systemOrange
            case .neutral: statusColor = secondary
            }
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: statusColor,
                .paragraphStyle: para]
            if rightToLeft {
                para.alignment = .right
                para.baseWritingDirection = .rightToLeft
            }
            var titleAttrsAligned = titleAttrs
            if rightToLeft { titleAttrsAligned[.paragraphStyle] = para }
            let switchSpace = showsToggle ? RowMetrics.heroSwitchW + 10 : 0
            ("Wantastic" as NSString).draw(
                in: mirrored(NSRect(x: inset, y: 27, width: bounds.width - 2 * inset - switchSpace, height: 21)),
                withAttributes: titleAttrsAligned)
            statusColor.setFill()
            NSBezierPath(ovalIn: mirrored(NSRect(x: inset + 2, y: 12, width: 5, height: 5))).fill()
            ((statusText.isEmpty ? text : statusText) as NSString).draw(
                in: mirrored(NSRect(x: inset + 12, y: 8, width: bounds.width - 2 * inset - 12, height: 16)),
                withAttributes: subAttrs)
            guard showsToggle else { return }
            let track = mirrored(NSRect(x: bounds.width - inset - RowMetrics.heroSwitchW, y: 22,
                                        width: RowMetrics.heroSwitchW, height: RowMetrics.heroSwitchH))
            var trackColor: NSColor = checked ? .controlAccentColor : NSColor.labelColor.withAlphaComponent(0.20)
            if !item.isEnabled { trackColor = trackColor.withAlphaComponent(0.42) }
            trackColor.setFill()
            NSBezierPath(roundedRect: track, xRadius: RowMetrics.heroSwitchH / 2, yRadius: RowMetrics.heroSwitchH / 2).fill()
            let on = checked != rightToLeft // a mirrored switch is on at its left
            let knob = NSRect(x: on ? track.maxX - 34 : track.minX + 2, y: track.minY + 2, width: 32, height: 20)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: knob, xRadius: 10, yRadius: 10).fill()
        case .pingResult:
            let attrs: [NSAttributedString.Key: Any] = [
                .font: titleFont, .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: para]
            (text as NSString).draw(
                in: NSRect(x: RowMetrics.rootTitleX, y: floor((bounds.height - 20) / 2),
                           width: bounds.width - RowMetrics.rootTitleX - RowMetrics.titleRight, height: 20),
                withAttributes: attrs)
        default:
            let symbol = style == .address ? "globe" : style == .latency ? "clock" : "arrow.up.arrow.down"
            let iconSize: CGFloat = style == .traffic ? 14 : RowMetrics.rootIconSize
            menuSymbol(symbol, size: iconSize, tint: primary)?.draw(
                in: NSRect(x: inset + (RowMetrics.rootIconSize - iconSize) / 2, y: floor((bounds.height - iconSize) / 2),
                           width: iconSize, height: iconSize))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: titleFont, .foregroundColor: item.isEnabled ? primary : secondary, .paragraphStyle: para]
            (text as NSString).draw(
                in: NSRect(x: RowMetrics.rootTitleX, y: floor((bounds.height - 20) / 2),
                           width: bounds.width - RowMetrics.rootTitleX - 15, height: 20),
                withAttributes: attrs)
        }
    }

    /// The sign-in card's height: the QR on its white backing, then the
    /// title and subtitle.
    static var signInHeight: CGFloat {
        RowMetrics.cardTop + loginQRPoints + 2 * RowMetrics.qrPad + RowMetrics.cardGap + RowMetrics.cardTitleH
            + RowMetrics.cardSubtitleH + RowMetrics.cardBottom
    }

    /// r flipped across the row's vertical centre line in a right-to-left
    /// menu.
    private func mirrored(_ r: NSRect) -> NSRect {
        guard rightToLeft else { return r }
        return NSRect(x: bounds.width - r.maxX, y: r.minY, width: r.width, height: r.height)
    }

    /// The signed-out card: the login QR code centred on a white rounded
    /// backing (so it scans in dark mode too), with its title and subtitle
    /// centred under it. It draws no selection: the row under it is the
    /// action.
    private func drawSignInCard() {
        let side = loginQRPoints + 2 * RowMetrics.qrPad
        let backing = NSRect(x: floor((bounds.width - side) / 2),
                             y: bounds.height - RowMetrics.cardTop - side, width: side, height: side)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: backing, xRadius: RowMetrics.qrRadius, yRadius: RowMetrics.qrRadius).fill()
        if let image {
            NSGraphicsContext.current?.imageInterpolation = .none
            image.draw(in: backing.insetBy(dx: RowMetrics.qrPad, dy: RowMetrics.qrPad))
        }
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byTruncatingTail
        para.baseWritingDirection = rightToLeft ? .rightToLeft : .natural
        let menuFont = enclosingMenuItem?.menu?.font ?? NSFont.menuFont(ofSize: 0)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: menuFont.pointSize, weight: .semibold),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para]
        let inset = RowMetrics.rootInset
        let titleY = backing.minY - RowMetrics.cardGap - RowMetrics.cardTitleH
        (text as NSString).draw(
            in: NSRect(x: inset, y: titleY, width: bounds.width - 2 * inset, height: RowMetrics.cardTitleH),
            withAttributes: titleAttrs)
        (statusText as NSString).draw(
            in: NSRect(x: inset, y: titleY - RowMetrics.cardSubtitleH, width: bounds.width - 2 * inset,
                       height: RowMetrics.cardSubtitleH),
            withAttributes: subAttrs)
    }
}

#endif
