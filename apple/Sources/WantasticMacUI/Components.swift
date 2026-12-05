#if os(macOS)
import AppKit
import SwiftUI
import WantasticConsole
import WantasticDevicePages
import WantasticKit

/// Mac sizes (MAC_MAIN_WINDOW.md section 10).
public enum MacScale {
    public static let heroHeight: CGFloat = 132
    public static let powerControl: CGFloat = 56
    public static let tileMinHeight: CGFloat = 92
    public static let tileMinHeightCaption: CGFloat = 104
    public static let sidebarIcon: CGFloat = 20
    public static let rowIcon: CGFloat = 24
    public static let cardIcon: CGFloat = 32
    public static let headerIcon: CGFloat = 48
    public static let margin: CGFloat = 24
    public static let sectionGap: CGFloat = 20
    public static let tileRadius: CGFloat = 18
    public static let cardRadius: CGFloat = 12
    public static let readableWidth: CGFloat = 880
    /// The page behind cards: a step below the card surface in both modes,
    /// so white (light) and #1C1C1E (dark) cards read as cards.
    static let pageBackground = Color.viz(0xF3F3F5, 0x121214)
    /// The sidebar never gets narrower than its labels.
    public static let sidebarMin: CGFloat = 220
    /// The widest pane minimum: Peers (table 440 + inspector 360) and
    /// Devices (list 300 + page 500).
    public static let detailMin: CGFloat = 850
    /// The Devices list column.
    public static let deviceListWidth: CGFloat = 310
    /// The Peers table's minimum (its column minimums and margins).
    public static let peersTableMin: CGFloat = 470
    /// The Peers inspector's minimum width.
    public static let inspectorMin: CGFloat = 370
    /// The window's minimum content width: the detail alone (the sidebar
    /// hides below `sidebarFits`).
    public static let windowMinWidth: CGFloat = detailMin + 30
    /// The narrowest window that shows the sidebar and the detail side by
    /// side; below it the sidebar is hidden, never squeezed.
    public static let sidebarFits: CGFloat = sidebarMin + detailMin + 20
    /// The Devices list: draggable between these widths.
    public static let deviceListRange: ClosedRange<CGFloat> = 260...460
    /// The Peers inspector: draggable between these widths.
    public static let inspectorRange: ClosedRange<CGFloat> = 340...560
}

/// A titled section: a sentence-case title over an opaque card, with an
/// optional footnote inside the card's bottom edge.
struct MacSection<Content: View, Accessory: View>: View {
    let title: String
    let accessory: Accessory
    let content: Content
    var footer: String?

    init(_ title: String, footer: String? = nil, @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                // Sentence case (owner rule: no all-caps headers).
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WTColor.textSecondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                accessory
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                content
                if let footer, !footer.isEmpty {
                    Divider().padding(.horizontal, 14)
                    Text(footer)
                        .font(.footnote)
                        .foregroundStyle(WTColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
            .wtCard(radius: MacScale.cardRadius, padding: 0)
            .clipShape(RoundedRectangle(cornerRadius: MacScale.cardRadius))
        }
    }
}

/// A row inside a card: icon circle, title, detail, trailing value.
struct MacRow<Trailing: View>: View {
    let title: String
    var detail: String?
    var symbol: String?
    var tint: WTTint = .devices
    let trailing: Trailing

    init(_ title: String, detail: String? = nil, symbol: String? = nil, tint: WTTint = .devices,
         @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.tint = tint
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            if let symbol { WTIconCircle(symbol, tint: tint, size: MacScale.rowIcon) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                if let detail, !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(WTColor.textSecondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 36)
    }
}

/// A label/value row with an optional copy button. Values that are
/// addresses or keys stay left to right.
struct ValueRow: View {
    let label: String
    let value: String
    var mono = false
    var copyable = false
    var symbol: String?
    var tint: WTTint = .devices
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            if let symbol { WTIconCircle(symbol, tint: tint, size: MacScale.rowIcon) }
            Text(label).foregroundStyle(.primary)
                .layoutPriority(1)
            Spacer(minLength: 12)
            // Never truncated: long addresses and keys wrap.
            Text(value)
                .font(mono ? .callout.monospaced() : .body)
                .foregroundStyle(WTColor.textSecondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .environment(\.layoutDirection, .leftToRight)
            if copyable && value != "—" {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help(label)
                .accessibilityLabel(label)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 34)
        .contextMenu {
            if value != "—" {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: { Label(label, systemImage: "doc.on.doc") }
            }
        }
        .onDrag { NSItemProvider(object: value as NSString) }
    }
}

/// Figures in one quiet card: label over value, no tint, no gradient.
struct QuietFigures: View {
    let items: [(String, String, String?)]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                if i > 0 { Divider().padding(.vertical, 4) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.0).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                    Text(item.1).font(.title3.weight(.semibold)).monospacedDigit()
                        .contentTransition(.numericText())
                    if let caption = item.2 {
                        Text(caption).font(.caption).foregroundStyle(WTColor.textSecondary).monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: MacScale.tileMinHeightCaption, alignment: .topLeading)
        .background(WTColor.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WTColor.hairline))
    }
}

/// Hairline between rows inside a card.
struct RowDivider: View {
    var inset: CGFloat = 14
    var body: some View { Divider().padding(.horizontal, inset) }
}

/// An inline error card with Try again and Get help (owner rule: every
/// error offers Get help).
struct ErrorCard: View {
    let title: String
    let message: String?
    let retryTitle: String?
    let helpTitle: String
    var retry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            WTIconCircle("exclamationmark.triangle.fill", tint: .danger, size: MacScale.cardIcon)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                if let message, !message.isEmpty {
                    Text(message).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if let retryTitle, let retry {
                        Button(retryTitle, action: retry).wtSecondaryButton()
                    }
                    WTGetHelpButton(helpTitle, style: .secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .wtCard(radius: MacScale.cardRadius)
    }
}

/// A small coloured status word with a shape (Differentiate Without Color).
struct StatusWord: View {
    let text: String
    let online: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: online ? "circle.fill" : "circle")
                .font(.system(size: 7, weight: .bold))
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(online ? WTTint.direct.text : WTColor.textSecondary)
    }
}

/// Signal bars 0–4 (Wi-Fi stations, cellular), with the value as label.
struct SignalBars: View {
    let bars: Int?

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill((bars ?? 0) > i ? Color.accentColor : WTColor.hairline)
                    .frame(width: 3, height: CGFloat(4 + i * 3))
            }
        }
        .accessibilityHidden(true)
    }
}

/// A capsule chip (device tab strip).
struct ChipButton: View {
    let title: String
    let symbol: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background {
                    if selected {
                        Capsule().fill(Color.accentColor)
                    } else {
                        Capsule().fill(WTColor.surface).overlay(Capsule().strokeBorder(WTColor.hairline))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }
}

/// A gauge bar (CPU, memory, storage).
struct UsageBar: View {
    let fraction: Double?
    var warnAt = 0.75
    var dangerAt = 0.9

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(WTColor.hairline)
                if let fraction {
                    Capsule()
                        .fill(fraction > dangerAt ? Viz.critical : (fraction > warnAt ? Viz.serious : Viz.series1))
                        .frame(width: max(4, geo.size.width * fraction))
                }
            }
        }
        .frame(height: 6)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Content of a scrolling pane: readable width, Mac margins.
    func macPane(maxWidth: CGFloat = MacScale.readableWidth) -> some View {
        self.frame(maxWidth: maxWidth, alignment: .leading)
            .padding(.horizontal, MacScale.margin)
            .padding(.vertical, MacScale.sectionGap)
            .frame(maxWidth: .infinity)
    }
}

/// Text that must stay left to right (addresses, keys, ports).
func ltrText(_ text: String) -> some View {
    Text(text).environment(\.layoutDirection, .leftToRight)
}

/// Copies plain text (no bidi marks) to the pasteboard.
@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
#endif

#if os(macOS)
/// A draggable divider between two panes of a plain stack (the Devices
/// list, the Peers inspector). A split view kept the page wider than the
/// window after a resize, so the width is a clamped state instead: it never
/// goes below or above `range`, nor leaves `minOther` for the other pane.
struct PaneDivider: View {
    @Binding var width: Double
    let range: ClosedRange<CGFloat>
    /// The pane being sized is on the trailing side (the inspector):
    /// dragging toward the leading edge widens it.
    var trailing = false
    @Environment(\.layoutDirection) private var direction
    @State private var start: Double?

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let origin = start ?? width
                                if start == nil { start = width }
                                var delta = Double(value.translation.width)
                                if direction == .rightToLeft { delta = -delta }
                                if trailing { delta = -delta }
                                width = min(max(origin + delta, Double(range.lowerBound)), Double(range.upperBound))
                            }
                            .onEnded { _ in start = nil }
                    )
                    .accessibilityHidden(true)
            }
    }
}
#endif
