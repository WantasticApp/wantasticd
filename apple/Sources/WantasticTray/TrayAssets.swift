// AppKit: the Mac's menu-bar tray only. The pure parts of this module
// (derivations, strings, data declaration) also build for iOS.
#if os(macOS)
import AppKit
import CoreImage
import Network
import WantasticControl
import WantasticKit

// The menu's images and its one network lookup: the state icon, the login
// QR code and the public IP. Ported from pkg/runner/tray_view.go,
// tray_extras.go and tray_publicip.go.

/// The drawn size of the login QR code, large enough for a phone camera at
/// arm's length.
let loginQRPoints: CGFloat = 180

/// The menu-bar icon: the Wantastic logo in the state colour. Drawn as a
/// vector so it is sharp on every display.
@MainActor
func trayIcon(_ state: TrayState, points: CGFloat = 22) -> NSImage {
    let c = trayStateColors[state] ?? (0x9C, 0xA3, 0xAF)
    let fill = NSColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    // flipped: the logo's points run top-down, as in the Go tray's PNG.
    let image = NSImage(size: NSSize(width: points, height: points), flipped: true) { rect in
        let path = NSBezierPath()
        for (i, p) in trayLogo.enumerated() {
            let pt = NSPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
            if i == 0 { path.move(to: pt) } else { path.line(to: pt) }
        }
        path.close()
        path.windingRule = .evenOdd
        fill.setFill()
        path.fill()
        return true
    }
    image.isTemplate = false
    image.accessibilityDescription = "Wantastic"
    return image
}

/// The claim link as a QR code: the claim flow the console's Scan QR and the
/// phone app read.
@MainActor
func loginQRImage(_ link: String) -> NSImage? {
    // The claim page opened from the code carries the app-session marker
    // (docs/app-sessions.md in the hub repo): no purchase UI.
    let link = ConsoleLink.marked(link)
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(link.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let code = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
          let cg = CIContext().createCGImage(code, from: code.extent) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: loginQRPoints, height: loginQRPoints))
}

/// The egress IP shown in the address row. A lookup runs at most every five
/// minutes (one minute after a failure) while the menu is open, and a new
/// tunnel session or exit node drops the old answer, so an old result can
/// never show after an exit switch.
@MainActor
final class PublicIPCache {
    private var key = TrayEgressKey(nil)
    private var generation = 0
    private var next = Date.distantPast
    private var ip = ""
    private var busy = false

    /// The known IP for st (nil while offline); starts a lookup when due and
    /// probe allows, calling done when it finishes.
    func refresh(_ st: StatusResponse?, now: Date, probe: Bool, done: @escaping @MainActor () -> Void) -> String {
        let k = TrayEgressKey(st)
        if k != key {
            (key, next, ip) = (k, .distantPast, "")
            generation += 1
        }
        if st != nil && probe && !busy && now >= next {
            busy = true
            next = now.addingTimeInterval(5 * 60)
            let gen = generation
            Task {
                let found = await lookupTrayPublicIP()
                self.busy = false
                guard gen == self.generation else { return }
                if let found {
                    self.ip = found
                } else {
                    self.next = Date().addingTimeInterval(60)
                }
                done()
            }
        }
        return ip
    }
}

/// Reads the public IPv4 address from the trace endpoint over a fresh IPv4
/// connection with no proxy, so the answer follows the current route (IPv4
/// follows the exit node's route on older exits too).
func lookupTrayPublicIP(timeout: TimeInterval = 3) async -> String? {
    guard let url = URL(string: trayPublicIPURL), let host = url.host else { return nil }
    let params = NWParameters.tls
    params.preferNoProxies = true
    if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
    let connection = NWConnection(host: NWEndpoint.Host(host), port: 443, using: params)
    let request = "GET \(url.path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\nUser-Agent: Wantastic\r\n\r\n"
    let reply = await HTTPExchange(connection: connection, request: Data(request.utf8), timeout: timeout).run()
    guard let reply, let text = String(data: reply, encoding: .utf8),
          let split = text.range(of: "\r\n\r\n"),
          text.hasPrefix("HTTP/1.1 200") || text.hasPrefix("HTTP/1.0 200") else { return nil }
    return readTrayPublicIP(String(text[split.upperBound...]))
}

/// One request on a connection, reading until the server closes it.
private final class HTTPExchange: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "app.wantastic.tray.publicip")
    // Touched only on queue.
    private var buffer = Data()
    private var continuation: CheckedContinuation<Data?, Never>?

    init(connection: NWConnection, request: Data, timeout: TimeInterval) {
        self.connection = connection
        self.request = request
        self.timeout = timeout
    }

    func run() async -> Data? {
        await withCheckedContinuation { c in
            queue.async {
                self.continuation = c
                self.connection.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        connection.send(content: request, completion: .contentProcessed { _ in })
                        receive()
                    case .failed, .cancelled:
                        finish(nil)
                    default:
                        break
                    }
                }
                self.connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + self.timeout) { self.finish(nil) }
            }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, complete, error in
            if let data { buffer.append(data) }
            if complete || error != nil || buffer.count > 16 << 10 {
                finish(buffer)
            } else {
                receive()
            }
        }
    }

    private func finish(_ data: Data?) {
        guard let c = continuation else { return }
        continuation = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        c.resume(returning: data)
    }
}

#endif
