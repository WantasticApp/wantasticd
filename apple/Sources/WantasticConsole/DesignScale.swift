import SwiftUI

/// The app's own scale: one place for the text-size cap and the density of
/// the iPhone and iPad screens (Home, Peers, Console, Settings).
///
/// Text: Dynamic Type follows the user's setting up to `maxTypeSize` (the
/// system default size), so a larger setting no longer blows up the layout.
/// Display Zoom cannot be overridden by an app; it only makes the window
/// smaller in points, which the size-derived metrics below absorb.
public struct DesignScale: Equatable, Sendable {
    /// The largest Dynamic Type size the app follows. One constant, so it
    /// can be tuned.
    public static let maxTypeSize: DynamicTypeSize = .large

    /// The connect control's diameter as a share of the width, and its bounds.
    public static let heroFraction: CGFloat = 0.32
    public static let heroMin: CGFloat = 120
    public static let heroMax: CGFloat = 168

    /// Below this height (points, inside the safe area) the screens use the
    /// compact layout: inline titles, tighter rows and gaps. An iPhone SE
    /// (667) or any phone in Display Zoom falls under it.
    public static let compactHeightLimit: CGFloat = 760

    public var width: CGFloat
    public var height: CGFloat

    public init(width: CGFloat = 390, height: CGFloat = 800) {
        self.width = width
        self.height = height
    }

    public init(_ size: CGSize) {
        self.init(width: size.width, height: size.height)
    }

    /// A short window: inline navigation titles and the tightest spacing.
    public var isCompactHeight: Bool { height > 0 && height < Self.compactHeightLimit }

    /// The connect control: about a third of the width, 120 to 168 points.
    public var heroDiameter: CGFloat {
        min(max(width * Self.heroFraction, Self.heroMin), Self.heroMax)
    }

    /// The halo around the connected control.
    public var haloWidth: CGFloat { (heroDiameter * 0.06).rounded() }

    /// The power glyph inside the control.
    public var heroGlyph: CGFloat { (heroDiameter * 0.36).rounded() }

    /// Space between the control and its status line.
    public var heroSpacing: CGFloat { isCompactHeight ? 10 : 14 }

    /// Home's hero connection tile (ios/UI_REDESIGN.md section 4.1.2).
    public var heroTileHeight: CGFloat { isCompactHeight ? 128 : 144 }

    /// A summary tile's shortest height; taller when it carries a caption.
    public func tileMinHeight(caption: Bool) -> CGFloat {
        switch (isCompactHeight, caption) {
        case (true, false): return 88
        case (false, false): return 96
        case (true, true): return 100
        case (false, true): return 108
        }
    }

    /// Vertical padding inside list rows.
    public var rowVerticalInset: CGFloat { isCompactHeight ? 7 : 9 }

    /// The shortest list row.
    public var minRowHeight: CGFloat { isCompactHeight ? 36 : 40 }

    /// Horizontal padding inside list rows (the system's own value).
    public var rowHorizontalInset: CGFloat {
        if #available(iOS 26.0, macOS 26.0, *) { return 20 }
        return 16
    }

    /// Insets for a dense list row (leading and trailing follow the layout
    /// direction).
    public var rowInsets: EdgeInsets {
        EdgeInsets(top: rowVerticalInset, leading: rowHorizontalInset,
                   bottom: rowVerticalInset, trailing: rowHorizontalInset)
    }
}

private struct DesignScaleKey: EnvironmentKey {
    static let defaultValue = DesignScale()
}

extension EnvironmentValues {
    /// The window's design scale (set once at the root from its size).
    public var designScale: DesignScale {
        get { self[DesignScaleKey.self] }
        set { self[DesignScaleKey.self] = newValue }
    }
}

extension View {
    /// Caps Dynamic Type at `DesignScale.maxTypeSize` and publishes the
    /// window's `DesignScale` from its size. Apply once at the root.
    public func appDesignScale() -> some View {
        modifier(DesignScaleRoot())
    }

    /// The dense list look: compact section gaps, shorter rows.
    public func denseList() -> some View {
        modifier(DenseList())
    }

    /// Dense padding on a list row (or on every row of a section).
    public func denseRow() -> some View {
        modifier(DenseRow())
    }

    /// An inline navigation title on short windows, the large title otherwise.
    public func adaptiveTitleDisplay() -> some View {
        modifier(AdaptiveTitleDisplay())
    }
}

private struct DesignScaleRoot: ViewModifier {
    @State private var scale = DesignScale()

    func body(content: Content) -> some View {
        content
            .environment(\.designScale, scale)
            .dynamicTypeSize(...DesignScale.maxTypeSize)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { update(proxy.size) }
                        .onChange(of: proxy.size) { _, size in update(size) }
                }
            }
    }

    private func update(_ size: CGSize) {
        let next = DesignScale(size)
        if next != scale { scale = next }
    }
}

private struct DenseList: ViewModifier {
    @Environment(\.designScale) private var scale

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListRowHeight, scale.minRowHeight)
        #else
        content
        #endif
    }
}

private struct DenseRow: ViewModifier {
    @Environment(\.designScale) private var scale

    func body(content: Content) -> some View {
        #if os(iOS)
        content.listRowInsets(scale.rowInsets)
        #else
        content
        #endif
    }
}

private struct AdaptiveTitleDisplay: ViewModifier {
    @Environment(\.designScale) private var scale

    func body(content: Content) -> some View {
        #if os(iOS)
        content.navigationBarTitleDisplayMode(scale.isCompactHeight ? .inline : .large)
        #else
        content
        #endif
    }
}
