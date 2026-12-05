import SwiftUI
import WantasticDevicePages
import WantasticKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// The building blocks of the device management pages (DEVICE_PARITY.md),
// shared by the Mac main window and the iPhone/iPad app: a titled card,
// rows, an error card with Get help, and confirmations. Sentence-case
// titles only (owner rule).

/// Sizes of the management pages (MAC_MAIN_WINDOW.md section 10).
enum DSScale {
    static let rowIcon: CGFloat = 24
    static let cardIcon: CGFloat = 32
    static let sectionGap: CGFloat = 20
    static let cardRadius: CGFloat = 12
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
            .wtCard(radius: DSScale.cardRadius, padding: 0)
            .clipShape(RoundedRectangle(cornerRadius: DSScale.cardRadius))
        }
    }
}

/// A row inside a card: icon circle, title, detail, trailing controls.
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
        Group {
            #if os(iOS)
            // Side by side when it fits; on a phone the controls go under
            // the title instead of overflowing the card.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    label
                    Spacer(minLength: 8)
                    trailing
                }
                VStack(alignment: .leading, spacing: 8) {
                    label
                    HStack(spacing: 8) { trailing }
                        .padding(.leading, symbol == nil ? 0 : DSScale.rowIcon + 10)
                }
            }
            #else
            HStack(spacing: 10) {
                label
                Spacer(minLength: 8)
                trailing
            }
            #endif
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 36)
    }

    private var label: some View {
        HStack(spacing: 10) {
            if let symbol { WTIconCircle(symbol, tint: tint, size: DSScale.rowIcon) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                if let detail, !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(WTColor.textSecondary).lineLimit(3)
                }
            }
        }
    }
}

/// A label and a value; addresses and keys stay left to right and wrap
/// instead of truncating.
struct ValueRow: View {
    let label: String
    let value: String
    var mono = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).layoutPriority(1)
            Spacer(minLength: 12)
            Text(value)
                .font(mono ? .callout.monospaced() : .body)
                .foregroundStyle(WTColor.textSecondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 34)
        .contextMenu {
            if value != "—" { Button { copyToPasteboard(value) } label: { Label(label, systemImage: "doc.on.doc") } }
        }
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
            WTIconCircle("exclamationmark.triangle.fill", tint: .danger, size: DSScale.cardIcon)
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
        .wtCard(radius: DSScale.cardRadius)
    }
}

/// A coloured status word with a shape, so it reads without colour.
struct ToneLabel: View {
    let text: String
    let tone: Tone

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: Self.symbol(tone))
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Self.color(tone))
        .labelStyle(.titleAndIcon)
    }

    static func symbol(_ t: Tone) -> String {
        switch t {
        case .good: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .bad: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        case .muted: return "circle"
        }
    }

    static func color(_ t: Tone) -> Color {
        switch t {
        case .good: return WTTint.direct.text
        case .warn: return .orange
        case .bad: return WTColor.danger
        case .info: return .accentColor
        case .muted: return WTColor.textSecondary
        }
    }
}

/// A gauge bar (CPU, memory, receive level).
struct UsageBar: View {
    let fraction: Double?
    var warnAt = 0.75
    var dangerAt = 0.9
    var tint: Color?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(WTColor.hairline)
                if let fraction {
                    Capsule()
                        .fill(tint ?? (fraction > dangerAt ? WTColor.danger : (fraction > warnAt ? Color.orange : Color.accentColor)))
                        .frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
                }
            }
        }
        .frame(height: 6)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityHidden(true)
    }
}

/// Copies plain text to the pasteboard.
@MainActor
func copyToPasteboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}

/// A confirmation that may ask for a typed word (destructive actions),
/// shown as a sheet so the word can be typed on both platforms.
struct ConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let action: String
    var destructive = true
    /// When set, the action stays disabled until this word is typed.
    var typed: String?
    /// Extra lines (the changes a write will make).
    var lines: [String] = []
    let run: @MainActor () async -> Void
}

struct ConfirmSheet: View {
    let request: ConfirmRequest
    let d: DeviceStrings
    let done: () -> Void
    @State private var word = ""
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.title).font(.headline)
            Text(request.message).font(.subheadline).foregroundStyle(WTColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !request.lines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(request.lines.enumerated()), id: \.offset) { _, line in
                        Label(line, systemImage: "arrow.right").font(.callout)
                    }
                }
            }
            if let typed = request.typed {
                VStack(alignment: .leading, spacing: 6) {
                    Text(d("p2.typeToConfirm", ["word": typed])).font(.subheadline)
                    TextField(typed, text: $word)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        #endif
                }
            }
            HStack {
                Spacer()
                Button(d("m.cancel"), role: .cancel) { done() }
                    .keyboardShortcut(.cancelAction)
                Button(request.action, role: request.destructive ? .destructive : nil) {
                    running = true
                    Task {
                        await request.run()
                        running = false
                        done()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(request.destructive ? WTColor.danger : .accentColor)
                .disabled(running || (request.typed.map { word.trimmingCharacters(in: .whitespaces) != $0 } ?? false))
                .keyboardShortcut(.defaultAction)
                if running { ProgressView().controlSize(.small) }
            }
        }
        .padding(20)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 320, idealWidth: 420)
        #endif
    }
}

extension View {
    /// Presents a `ConfirmRequest` as a sheet.
    func confirmSheet(_ request: Binding<ConfirmRequest?>, d: DeviceStrings) -> some View {
        sheet(item: request) { r in
            ConfirmSheet(request: r, d: d) { request.wrappedValue = nil }
        }
    }
}

/// The outcome line under a card after an action ran.
struct ActionNotice: View {
    let text: String
    let tone: Tone

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: ToneLabel.symbol(tone)).foregroundStyle(ToneLabel.color(tone))
            Text(text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

/// The text of an operate reply for a notice: done, waiting, or why not.
@MainActor
func operateNotice(_ reply: WUSPOperateReply?, page: DevicePageModel, d: DeviceStrings) -> (String, Tone) {
    guard let reply else { return (writeErrorText(page.writeError ?? "", d), .bad) }
    switch reply.outcome {
    case .success: return (d("m.notice.done"), .good)
    case .pending: return (d("m.notice.pending"), .info)
    case .failed(let m): return (writeErrorText(m, d), .bad)
    }
}

/// "12.3 °C", "45 %"; "—" for nothing.
func fmt(_ v: Double?, _ unit: String = "", digits: Int = 0) -> String {
    guard let v, v.isFinite else { return "—" }
    let n = digits == 0 ? String(Int(v.rounded())) : String(format: "%.\(digits)f", v)
    return unit.isEmpty ? n : n + " " + unit
}

extension Notification.Name {
    /// Refresh (⌘R on the Mac): the same name as the Mac window's.
    static let wantasticRefresh = Notification.Name("app.wantastic.refresh")
}

extension View {
    /// A sheet's size on the Mac; on iOS sheets take the screen's width.
    func dsSheetFrame(width: CGFloat? = nil, minWidth: CGFloat? = nil, minHeight: CGFloat? = nil) -> some View {
        #if os(macOS)
        return self.frame(width: width).frame(minWidth: minWidth, minHeight: minHeight)
        #else
        return self
        #endif
    }
}
