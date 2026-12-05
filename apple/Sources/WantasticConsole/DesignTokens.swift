import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// The iPhone and iPad design language (ios/UI_REDESIGN.md sections 2.3, 3
// and 10): colour tokens with their light, dark and increased-contrast
// variants, spacing, radii, type, and the few custom pieces (tiles, cards,
// icon circles). Every glass call goes through `wtGlass` and the button
// wrappers here, so the iOS 26 tier and the iOS 17–25 fallback (and Reduce
// Transparency) are decided in one place.

// MARK: - Colours

extension Color {
    /// A colour with a light and a dark value (sRGB hex), resolved by the
    /// system for the current appearance.
    static func wt(_ light: UInt32, _ dark: UInt32) -> Color {
        #if canImport(UIKit)
        return Color(UIColor { traits in
            UIColor(wtHex: traits.userInterfaceStyle == .dark ? dark : light)
        })
        #elseif canImport(AppKit)
        return Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(wtHex: isDark ? dark : light)
        })
        #else
        return Color(red: Double((light >> 16) & 0xFF) / 255, green: Double((light >> 8) & 0xFF) / 255,
                     blue: Double(light & 0xFF) / 255)
        #endif
    }
}

#if canImport(UIKit)
extension UIColor {
    convenience init(wtHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
#elseif canImport(AppKit)
extension NSColor {
    convenience init(wtHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
#endif

/// Surfaces and text (section 3.1). Every text pair here is at least 4.5:1.
public enum WTColor {
    /// Cards, list sections (white / #1C1C1E).
    public static let surface = Color.wt(0xFFFFFF, 0x1C1C1E)
    /// The Reduce Transparency stand-in for glass.
    public static let surfaceRaised = Color.wt(0xFFFFFF, 0x2C2C2E)
    /// Card and tile edges (black 8% / white 10%).
    public static let hairline: Color = {
        #if canImport(UIKit)
        return Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.10) : UIColor(white: 0, alpha: 0.08)
        })
        #else
        return Color.primary.opacity(0.09)
        #endif
    }()
    /// Essential secondary text: IPs, path words, handshake times.
    public static let textSecondary = Color.wt(0x6C6C70, 0xAEAEB2)
    /// Tint, links, the selected tab.
    public static let accent = Color.wt(0x0A6FE8, 0x409CFF)
    /// Destructive rows and buttons.
    public static let danger = Color.wt(0xC4271C, 0xFF6961)
}

/// The status tints (section 3.2): a top-leading → bottom-trailing gradient
/// that carries white text at 4.5:1 or more at both stops, the top colour as
/// the solid fill of the status's icon circle, and a text variant.
public enum WTTint: String, Sendable, CaseIterable {
    case direct, relay, exit, exitOff, devices, heroOn, heroBusy, heroWarn, danger

    public var top: Color {
        switch self {
        case .direct: return .wt(0x16884A, 0x1B7F45)
        case .relay: return .wt(0x5856D6, 0x4A48C0)
        case .exit: return .wt(0x0A6FE8, 0x0A63CF)
        case .exitOff: return .wt(0x6E6E73, 0x4A4A4F)
        case .devices: return .wt(0x48484A, 0x48484A)
        case .heroOn: return .wt(0x16884A, 0x167A41)
        case .heroBusy: return .wt(0x1F6FE0, 0x1E5BC2)
        case .heroWarn: return .wt(0xB85C00, 0xA65300)
        case .danger: return .wt(0xC4271C, 0xB3261E)
        }
    }

    public var bottom: Color {
        switch self {
        case .direct: return .wt(0x0E6B37, 0x0E5530)
        case .relay: return .wt(0x3634A3, 0x2B2990)
        case .exit: return .wt(0x0050C0, 0x063F94)
        case .exitOff: return .wt(0x48484A, 0x2C2C2E)
        case .devices: return .wt(0x1C1C1E, 0x2C2C2E)
        case .heroOn: return .wt(0x0B5F30, 0x0A4A26)
        case .heroBusy: return .wt(0x1650B8, 0x123A85)
        case .heroWarn: return .wt(0x8F4500, 0x6E3500)
        case .danger: return .wt(0x9E1F16, 0x7F1A13)
        }
    }

    /// The status word's colour on a white or #1C1C1E surface ("Direct").
    public var text: Color {
        switch self {
        case .direct, .heroOn: return .wt(0x16884A, 0x30D158)
        case .relay: return .wt(0x5856D6, 0x7D7AFF)
        case .exit, .heroBusy: return WTColor.accent
        case .exitOff: return WTColor.textSecondary
        case .devices: return .primary
        case .heroWarn: return .wt(0xB85C00, 0xFF9F0A)
        case .danger: return WTColor.danger
        }
    }

    public var gradient: LinearGradient {
        LinearGradient(colors: [top, bottom], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

// MARK: - Spacing, radii, type

/// The 4-point spacing scale (section 10.2).
public enum WTSpace {
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
    public static let xxxl: CGFloat = 32
}

/// Corner radii (section 10.3), always continuous.
public enum WTRadius {
    public static let tile: CGFloat = 20
    public static let miniTile: CGFloat = 16
    public static let hero: CGFloat = 26
    public static let card: CGFloat = 26

    public static func rect(_ radius: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}

/// Text styles only (section 10.1), so the Dynamic Type cap holds everywhere.
public enum WTType {
    public static let screenTitle = Font.largeTitle.bold()
    public static let tileValue = Font.system(.title, design: .rounded).weight(.bold).monospacedDigit()
    public static let heroTitle = Font.title2.bold()
    public static let cardTitle = Font.headline
    public static let rowTitle = Font.body
    public static let body = Font.subheadline
    public static let tileLabel = Font.subheadline.weight(.semibold)
    public static let rowDetail = Font.footnote
    public static let tileCaption = Font.footnote.weight(.medium)
    public static let heroCaption = Font.footnote.weight(.medium).monospacedDigit()
    public static let footer = Font.footnote
}

// MARK: - Glass and buttons

extension View {
    /// Glass on iOS 26 and later; an opaque raised surface with a hairline
    /// under Reduce Transparency; a material before iOS 26.
    public func wtGlass<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(WTGlass(shape: shape, tint: tint, interactive: interactive))
    }

    /// Glass over a coloured surface (the hero), whose content is white:
    /// clear glass, darkened by `base` (a tint's bottom colour, which carries
    /// white at 4.5:1) so a white glyph keeps 3:1 or more in light mode too.
    /// Reduce Transparency: `base` opaque. iOS 17–25: `base` over a dark
    /// material. `id`/`namespace`: the iOS 26 morph (`glassEffectID`).
    public func wtGlassOnColour<S: Shape>(_ shape: S, base: Color, interactive: Bool = false,
                                          id: String? = nil, namespace: Namespace.ID? = nil) -> some View {
        modifier(WTGlassOnColour(shape: shape, base: base, interactive: interactive, id: id, namespace: namespace))
    }

    /// A morph id for `wtGlass`/`wtGlassOnColour` content inside a
    /// `WTGlassContainer` (iOS 26; nothing before).
    public func wtGlassID(_ id: String, in namespace: Namespace.ID) -> some View {
        modifier(WTGlassID(id: id, namespace: namespace))
    }

    /// The screen's one filled button: `.glassProminent` on iOS 26, a filled
    /// capsule before.
    public func wtProminentButton(tint: Color? = nil) -> some View {
        modifier(WTButton(prominent: true, tint: tint))
    }

    /// A secondary button: `.glass` on iOS 26, a bordered capsule before.
    public func wtSecondaryButton(tint: Color? = nil) -> some View {
        modifier(WTButton(prominent: false, tint: tint))
    }

    /// A tile's opaque gradient, with the hairline in dark mode and the flat
    /// bottom colour under Increase Contrast.
    public func wtTileBackground(_ tint: WTTint, radius: CGFloat = WTRadius.tile) -> some View {
        modifier(WTTileBackground(tint: tint, radius: radius))
    }

    /// An opaque card on the `surface` colour.
    public func wtCard(radius: CGFloat = WTRadius.card, padding: CGFloat = WTSpace.l) -> some View {
        modifier(WTCardBackground(radius: radius, padding: padding))
    }
}

/// Glass shapes that morph into each other (`GlassEffectContainer` on iOS
/// 26; a plain container before).
public struct WTGlassContainer<Content: View>: View {
    let content: Content

    public init(@ViewBuilder _ content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            GlassEffectContainer { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct WTGlassID: ViewModifier {
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            content.glassEffectID(id, in: namespace)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct WTGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *), !reduceTransparency {
            content.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder private func fallback(_ content: Content) -> some View {
        if let tint {
            // A tinted glass (a prominent control): the tint itself.
            content.background(tint, in: shape)
        } else if reduceTransparency {
            content
                .background(WTColor.surfaceRaised, in: shape)
                .overlay(shape.stroke(WTColor.hairline, lineWidth: 1))
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.stroke(WTColor.hairline, lineWidth: 1))
        }
    }
}

private struct WTGlassOnColour<S: Shape>: ViewModifier {
    let shape: S
    let base: Color
    let interactive: Bool
    let id: String?
    let namespace: Namespace.ID?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        // The base under the content (content draws above the glass), so the
        // glyph's contrast never depends on what the glass shows through.
        let based = content.background(base.opacity(reduceTransparency ? 1 : 0.8), in: shape)
        #if os(iOS)
        if #available(iOS 26.0, *), !reduceTransparency {
            if let id, let namespace {
                based.glassEffect(Glass.clear.interactive(interactive), in: shape)
                    .glassEffectID(id, in: namespace)
                    .environment(\.colorScheme, .dark)
            } else {
                based.glassEffect(Glass.clear.interactive(interactive), in: shape)
                    .environment(\.colorScheme, .dark)
            }
        } else {
            fallback(based)
        }
        #else
        fallback(based)
        #endif
    }

    @ViewBuilder private func fallback(_ content: some View) -> some View {
        if reduceTransparency {
            content.overlay(shape.stroke(Color.white.opacity(0.35), lineWidth: 1))
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .environment(\.colorScheme, .dark)
                .overlay(shape.stroke(Color.white.opacity(0.35), lineWidth: 1))
        }
    }
}

private struct WTButton: ViewModifier {
    let prominent: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent).tint(tint)
            } else {
                content.buttonStyle(.glass).tint(tint)
            }
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder private func fallback(_ content: Content) -> some View {
        if prominent {
            content.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(tint)
        } else {
            content.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(tint)
        }
    }
}

private struct WTTileBackground: ViewModifier {
    let tint: WTTint
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = WTRadius.rect(radius)
        let increased = contrast == .increased
        content
            .background {
                if increased {
                    shape.fill(tint.bottom)
                } else {
                    shape.fill(tint.gradient)
                }
            }
            .overlay {
                if scheme == .dark || increased {
                    shape.strokeBorder(WTColor.hairline, lineWidth: 1)
                }
            }
    }
}

private struct WTCardBackground: ViewModifier {
    let radius: CGFloat
    let padding: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = WTRadius.rect(radius)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WTColor.surface, in: shape)
            .overlay {
                if scheme == .dark || contrast == .increased {
                    shape.strokeBorder(WTColor.hairline, lineWidth: 1)
                }
            }
    }
}

// MARK: - Pieces

/// A coloured circle with a white glyph (rows 30 pt, cards 36, headers 56,
/// onboarding 96). The glyph alone carries 4.5:1 on every tint.
public struct WTIconCircle: View {
    let symbol: String
    let tint: WTTint
    let size: CGFloat
    let gradient: Bool

    public init(_ symbol: String, tint: WTTint, size: CGFloat = 30, gradient: Bool = false) {
        self.symbol = symbol
        self.tint = tint
        self.size = size
        self.gradient = gradient
    }

    public var body: some View {
        ZStack {
            if gradient {
                Circle().fill(tint.gradient)
            } else {
                Circle().fill(tint.top)
            }
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
                .symbolRenderingMode(.monochrome)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Initials in an accent gradient circle (accounts).
public struct WTInitialsCircle: View {
    let name: String
    let size: CGFloat

    public init(_ name: String, size: CGFloat = 30) {
        self.name = name
        self.size = size
    }

    public static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "@" || $0 == "-" || $0 == "_" })
        if words.count >= 2, let a = words[0].first, let b = words[1].first {
            return String([a, b]).uppercased()
        }
        return String(name.prefix(2)).uppercased()
    }

    public var body: some View {
        Text(Self.initials(name))
            .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(WTTint.exit.gradient, in: Circle())
            .accessibilityHidden(true)
    }
}

/// A summary tile (Reminders anatomy): symbol top-leading, value
/// top-trailing, label bottom-leading, optional one-line caption. Opaque:
/// white text on a gradient, so every pair passes AA.
public struct WTSummaryTile: View {
    let symbol: String
    let value: String
    let label: String
    let caption: String?
    let tint: WTTint
    let minHeight: CGFloat
    let reduced: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    public init(symbol: String, value: String, label: String, caption: String? = nil, tint: WTTint,
                minHeight: CGFloat = 88, reduced: Bool = false) {
        self.symbol = symbol
        self.value = value
        self.label = label
        self.caption = caption
        self.tint = tint
        self.minHeight = minHeight
        self.reduced = reduced
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: WTSpace.xs) {
            HStack(alignment: .top, spacing: WTSpace.s) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.15), in: Circle())
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                Text(value)
                    .font(WTType.tileValue)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(reduced ? .opacity : .numericText())
            }
            Spacer(minLength: WTSpace.s)
            Text(label)
                .font(contrast == .increased ? WTType.tileLabel.bold() : WTType.tileLabel)
                .foregroundStyle(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(WTType.tileCaption)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(WTSpace.m)
        .frame(maxWidth: .infinity, minHeight: minHeight, maxHeight: .infinity, alignment: .topLeading)
        .wtTileBackground(tint)
        .contentShape(WTRadius.rect(WTRadius.tile))
    }
}

/// A tile press: the system highlight and a slight scale (not with Reduce
/// Motion).
public struct WTTileButtonStyle: ButtonStyle {
    let reduced: Bool

    public init(reduced: Bool = false) {
        self.reduced = reduced
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed && !reduced ? 0.97 : 1)
            .animation(reduced ? nil : .spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Where "Get help" goes: the docs (no more specific page exists yet).
public enum WTHelp {
    public static let docsURL = URL(string: "https://wantastic.app/docs")!
}

/// "Get help": every error, blocked or attention state offers it. Opens the
/// docs in the browser. `.link` in lists and text, `.secondary` as a glass
/// capsule beside a card's action; `iconOnly` keeps the title for VoiceOver.
public struct WTGetHelpButton: View {
    public enum Style: Sendable { case link, secondary }

    let title: String
    let url: URL
    let style: Style
    let iconOnly: Bool
    @Environment(\.openURL) private var openURL

    public init(_ title: String, url: URL = WTHelp.docsURL, style: Style = .link, iconOnly: Bool = false) {
        self.title = title
        self.url = url
        self.style = style
        self.iconOnly = iconOnly
    }

    public var body: some View {
        let button = Button { openURL(url) } label: {
            Label(title, systemImage: "questionmark.circle")
                .labelStyle(WTHelpLabelStyle(iconOnly: iconOnly))
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("getHelp")
        switch style {
        case .link:
            button
                .font(WTType.body.weight(.semibold))
                .foregroundStyle(WTColor.accent)
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        case .secondary:
            button
                .font(.headline)
                .lineLimit(1)
                .controlSize(.regular)
                .wtSecondaryButton()
        }
    }
}

private struct WTHelpLabelStyle: LabelStyle {
    let iconOnly: Bool

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly {
            configuration.icon.frame(minWidth: 22, minHeight: WTAttentionCard.labelHeight)
        } else {
            HStack(spacing: 6) {
                configuration.icon
                configuration.title
            }
            .frame(minHeight: WTAttentionCard.labelHeight)
        }
    }
}

/// The "explanatory card" (Reminders): an icon circle, a title, text, at
/// most one action, "Get help", and a close button when dismissible. The
/// buttons are one 44 pt row (the SE height budget, UI_REDESIGN.md 4.1.4).
public struct WTAttentionCard: View {
    /// A button label's height: the regular glass capsule adds 7 pt above
    /// and below, so the button is 44 pt.
    static let labelHeight: CGFloat = 30

    let symbol: String
    let tint: WTTint
    let title: String
    let message: String
    let buttonTitle: String?
    let buttonIdentifier: String
    let prominent: Bool
    let helpTitle: String
    let helpURL: URL
    let dismissLabel: String?
    let action: () -> Void
    let dismiss: (() -> Void)?

    public init(symbol: String, tint: WTTint, title: String, message: String, buttonTitle: String? = nil,
                buttonIdentifier: String = "attentionAction", prominent: Bool = false,
                helpTitle: String, helpURL: URL = WTHelp.docsURL, dismissLabel: String? = nil,
                action: @escaping () -> Void = {}, dismiss: (() -> Void)? = nil) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.message = message
        self.buttonTitle = buttonTitle
        self.buttonIdentifier = buttonIdentifier
        self.prominent = prominent
        self.helpTitle = helpTitle
        self.helpURL = helpURL
        self.dismissLabel = dismissLabel
        self.action = action
        self.dismiss = dismiss
    }

    public var body: some View {
        // Tighter than a plain card (12 pt, 8 pt to the buttons): a 3-line
        // message keeps its buttons above the tab bar on an SE.
        VStack(alignment: .leading, spacing: WTSpace.s) {
            HStack(alignment: .top, spacing: WTSpace.m) {
                WTIconCircle(symbol, tint: tint, size: 36)
                VStack(alignment: .leading, spacing: WTSpace.xs) {
                    Text(title)
                        .font(WTType.cardTitle)
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(message)
                        .font(WTType.body)
                        .foregroundStyle(WTColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let dismiss, let dismissLabel {
                    Button(action: dismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(WTColor.textSecondary)
                            .frame(width: 28, height: 28)
                            .wtGlass(Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(-8)
                    .accessibilityLabel(dismissLabel)
                    .accessibilityIdentifier("attentionDismiss")
                }
            }
            // One row: the action, then "Get help" (its icon alone when a
            // long translation would not fit beside the action).
            ViewThatFits(in: .horizontal) {
                buttons(iconOnlyHelp: false)
                buttons(iconOnlyHelp: true)
            }
        }
        .wtCard(padding: WTSpace.m)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attentionCard")
    }

    private func buttons(iconOnlyHelp: Bool) -> some View {
        HStack(spacing: WTSpace.s) {
            if let buttonTitle {
                Button(action: action) {
                    Text(buttonTitle)
                        .font(.headline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: Self.labelHeight)
                }
                .controlSize(.regular)
                .modifier(AttentionButtonStyle(prominent: prominent))
                .accessibilityIdentifier(buttonIdentifier)
            }
            WTGetHelpButton(helpTitle, url: helpURL, style: .secondary, iconOnly: iconOnlyHelp)
            if buttonTitle == nil { Spacer(minLength: 0) }
        }
    }
}

private struct AttentionButtonStyle: ViewModifier {
    let prominent: Bool

    func body(content: Content) -> some View {
        if prominent {
            content.wtProminentButton(tint: WTColor.accent)
        } else {
            content.wtSecondaryButton()
        }
    }
}

/// A status capsule: primary text on a 12% tint (never a status text colour
/// on a tint, section 12.2).
public struct WTStatusCapsule: View {
    let text: String
    let symbol: String?
    let tint: WTTint

    public init(_ text: String, symbol: String? = nil, tint: WTTint) {
        self.text = text
        self.symbol = symbol
        self.tint = tint
    }

    public var body: some View {
        HStack(spacing: WTSpace.xs) {
            if let symbol {
                Image(systemName: symbol).foregroundStyle(tint.text).accessibilityHidden(true)
            }
            Text(text).foregroundStyle(.primary)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, WTSpace.m)
        .padding(.vertical, 6)
        .background(tint.top.opacity(0.12), in: Capsule())
    }
}

/// A small opaque stat tile (Peer detail min / avg / max).
public struct WTMiniTile: View {
    let value: String
    let label: String

    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(WTType.rowDetail)
                .foregroundStyle(WTColor.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .wtCard(radius: WTRadius.miniTile, padding: WTSpace.m)
        .accessibilityElement(children: .combine)
    }
}

/// A list row's leading icon circle and title (Settings, Console menus).
public struct WTIconRow<Trailing: View>: View {
    let title: String
    let symbol: String
    let tint: WTTint
    let titleColor: Color
    let trailing: Trailing

    public init(_ title: String, symbol: String, tint: WTTint, titleColor: Color = .primary,
                @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.titleColor = titleColor
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: WTSpace.m) {
            WTIconCircle(symbol, tint: tint)
            Text(title)
                .font(WTType.rowTitle)
                .foregroundStyle(titleColor)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .contentShape(Rectangle())
    }
}

extension WTIconRow where Trailing == EmptyView {
    public init(_ title: String, symbol: String, tint: WTTint, titleColor: Color = .primary) {
        self.init(title, symbol: symbol, tint: tint, titleColor: titleColor) { EmptyView() }
    }
}
