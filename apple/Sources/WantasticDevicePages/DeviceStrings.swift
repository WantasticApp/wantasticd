import Foundation
import WantasticKit

/// The device pages', tools' and terminal's strings in the five languages
/// (MAC_MAIN_WINDOW.md section 12.4). Templates use `{name}` placeholders,
/// as the console catalog. "Wantastic", "SSH", "VPN", "Wi-Fi", "LAN", "NAT",
/// "DNS", "DHCP", "IPv4/IPv6", "MAC", "RSRP/RSRQ/SINR", "IMEI", "APN",
/// "WinBox", "Windows App" and units are not translated.
public struct DeviceStrings: Sendable {
    public static let languages = ["en", "fr", "ar", "es", "de"]
    public let language: String
    /// The iPhone/iPad app: "iPhone" or "iPad" (nil on the Mac). Keys with
    /// an "ios." variant then use it, with `{here}` set to this word.
    public let here: String?

    public init(_ language: String, here: String? = nil) {
        self.language = Self.languages.contains(language) ? language : "en"
        self.here = here
    }

    public static let english = DeviceStrings("en")

    public var isRightToLeft: Bool { language == "ar" }
    public var locale: Locale { Locale(identifier: language) }

    public func callAsFunction(_ key: String, _ values: [String: String] = [:]) -> String {
        let catalog = deviceCatalog[language]
        let english = deviceCatalog["en"]
        var text: String
        if here != nil, let ios = catalog?["ios." + key] ?? english?["ios." + key] {
            text = ios
        } else {
            text = catalog?[key] ?? parityCatalog[language]?[key] ?? parity2Catalog[language]?[key] ?? english?[key]
                ?? parityCatalog["en"]?[key] ?? parity2Catalog["en"]?[key] ?? key
        }
        if let here { text = text.replacingOccurrences(of: "{here}", with: here) }
        for (name, value) in values {
            text = text.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return text
    }

    /// Text that stays left to right inside Arabic (addresses, keys, units).
    public func ltr(_ text: String) -> String {
        isRightToLeft ? "\u{2066}" + text + "\u{2069}" : text
    }

    public func ms(_ value: Double?) -> String {
        guard let value else { return "—" }
        return ltr(value < 10 ? String(format: "%.1f ms", value) : String(format: "%.0f ms", value))
    }

    public func bytes(_ value: Int64?) -> String {
        guard let value else { return "—" }
        return ltr(ByteText.string(value, locale: locale))
    }

    /// Bits per second → "12.4 Mbit/s".
    public func bitrate(_ bps: Double?) -> String {
        guard let bps, bps >= 0 else { return "—" }
        let units = ["bit/s", "kbit/s", "Mbit/s", "Gbit/s"]
        var v = bps
        var i = 0
        while v >= 1000, i < units.count - 1 {
            v /= 1000
            i += 1
        }
        return ltr(String(format: v < 10 ? "%.1f %@" : "%.0f %@", v, units[i]))
    }

    public func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return ltr((value / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale)))
    }

    public func duration(seconds: Int?) -> String {
        guard let seconds, seconds > 0 else { return "—" }
        let d = Duration.seconds(seconds)
        if seconds >= 86_400 {
            return d.formatted(.units(allowed: [.days, .hours], width: .abbreviated).locale(locale))
        }
        return d.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(locale))
    }

    public func relative(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }

    public func tabTitle(_ tab: DeviceTab) -> String { self(tab.titleKey) }

    /// A word for a device-reported value ("online", "api_error"): the
    /// catalog's when it has one, else the value itself.
    public func or(_ key: String, _ fallback: String) -> String {
        let text = self(key)
        return text == key ? fallback : text
    }

    public func remoteTitle(_ kind: RemoteKind) -> String { self("action." + kind.rawValue) }

    /// "SSH to office-gw".
    public func remoteTo(_ kind: RemoteKind, device: String) -> String {
        self("action." + kind.rawValue + "To", ["device": device])
    }

    public func absence(_ a: RemoteAbsence) -> String {
        switch a {
        case .off(let k): return self("tools.off", ["service": remoteTitle(k)])
        case .loopbackOnly(let k): return self("tools.loopback", ["service": remoteTitle(k)])
        case .notListening(let k): return self("tools.notListening", ["service": remoteTitle(k)])
        case .noAnswer(let k): return self("tools.noAnswerKind", ["service": remoteTitle(k)])
        }
    }

    /// Why a direct tool cannot run (section 8.5); nil when it can.
    public func reason(_ access: DirectAccess) -> String? {
        switch access {
        case .ok: return nil
        case .tunnelDown: return self("tools.connectFirst")
        case .otherAccount(let name): return self("tools.otherAccount", ["account": name ?? "—"])
        case .offline(let device): return self("tools.offline", ["device": device])
        case .noAddress: return self("tools.noAddress")
        }
    }

    /// The warning beside a direct tool that may run but whose account
    /// match is unproven; nil when there is nothing to warn about.
    public func warning(_ access: DirectAccess, account: AccountMatch) -> String? {
        access == .ok && account == .unknown ? self("tools.accountUnverified") : nil
    }
}

let deviceCatalog: [String: [String: String]] = [
    "en": [
        "tab.overview": "Overview", "tab.interfaces": "Interfaces", "tab.wifi": "Wi-Fi", "tab.cellular": "Cellular",
        "tab.lan": "LAN", "tab.users": "Users", "tab.firewall": "Firewall", "tab.routes": "Routes",
        "tab.dns": "DNS & DHCP", "tab.information": "Information", "tab.tools": "Tools", "tab.more": "More",

        "header.online": "Online", "header.offline": "Offline",
        "header.shared": "Shared by {owner} · View only",
        "header.lastReported": "Last reported {age}", "header.neverReported": "This device hasn't reported its details yet.",
        "header.neverReportedRouterOS": "This device hasn't reported its details yet. Here is what RouterOS reports instead.",
        "header.stale": "This device's details are out of date. Last reported {age}.",
        "header.refresh": "Refresh", "header.refreshing": "Asking the device…",

        "action.ssh": "SSH", "action.vnc": "Screen Share", "action.rdp": "Remote Desktop", "action.web": "Web page",
        "action.winbox": "Winbox", "action.ping": "Ping", "action.trace": "Traceroute",
        "action.sshTo": "SSH to {device}", "action.vncTo": "Screen Share with {device}",
        "action.rdpTo": "Remote Desktop to {device}",
        "action.newWindow": "Open in New Window", "action.tools": "Tools",

        "state.loadFailed": "Couldn't load this device's details", "state.tryAgain": "Try again",
        "state.noData": "This device doesn't report this information.", "state.loading": "Loading…",
        "state.timeout": "The Wantastic console didn't answer in time.",
        "state.offline": "Not connected to the Wantastic console.",

        "common.copy": "Copy", "common.copied": "Copied", "common.close": "Close", "common.cancel": "Cancel",
        "common.done": "Done", "common.getHelp": "Get help", "common.on": "On", "common.off": "Off",
        "common.yes": "Yes", "common.no": "No", "common.unknown": "Unknown", "common.auto": "Auto",
        "common.up": "Up", "common.down": "Down", "common.open": "Open",

        "ov.status": "Status", "ov.uptime": "Uptime", "ov.traffic": "Traffic", "ov.lastSeen": "Last seen",
        "ov.cpu": "CPU", "ov.memory": "Memory", "ov.storage": "Storage", "ov.health": "Health",
        "ov.speedTest": "Daily speed test", "ov.download": "Download", "ov.upload": "Upload", "ov.latency": "Latency",
        "ov.speedTestNote": "Measured by the device once a day. Opening this page never starts a test.",
        "ov.identity": "Device", "ov.manufacturer": "Manufacturer", "ov.model": "Model", "ov.software": "Software",
        "ov.hardware": "Hardware", "ov.serial": "Serial number", "ov.hostname": "Host name",
        "ov.addresses": "Addresses", "ov.vpnIP": "VPN address", "ov.publicIP": "Public address",
        "ov.location": "Location", "ov.openMap": "Open in Maps",

        "if.name": "Name", "if.status": "Status", "if.ipv4": "IPv4", "if.ipv6": "IPv6", "if.mac": "MAC",
        "if.speed": "Speed", "if.traffic": "Received / sent", "if.rate": "Now",

        "wifi.radios": "Radios", "wifi.ssids": "Networks", "wifi.stations": "Connected devices",
        "wifi.band": "Band", "wifi.channel": "Channel", "wifi.width": "Width", "wifi.power": "Transmit power",
        "wifi.noise": "Noise", "wifi.utilisation": "Channel use", "wifi.signal": "Signal", "wifi.rate": "Rate",
        "wifi.standard": "Standard", "wifi.hidden": "Hidden", "wifi.noStations": "No devices connected.",
        "wifi.radio": "Radio", "wifi.ssid": "Network", "wifi.snr": "SNR", "wifi.stationCount": "Devices",

        "cell.technology": "Technology", "cell.operator": "Operator", "cell.band": "Band", "cell.cell": "Cell",
        "cell.imei": "IMEI", "cell.apn": "APN", "cell.carriers": "Carriers", "cell.temperature": "Temperature",
        "cell.signal": "Signal", "cell.role": "Role", "cell.location": "GNSS location", "cell.modem": "Modem",

        "lan.title": "Devices on its networks", "lan.address": "Address", "lan.mac": "MAC", "lan.vendor": "Vendor",
        "lan.host": "Name", "lan.interface": "Interface", "lan.lastSeen": "Last seen", "lan.gateway": "Gateway",
        "lan.reachable": "Reachable",

        "users.accounts": "Accounts", "users.sessions": "Sessions", "users.admin": "Administrator",
        "users.standard": "Standard", "users.disabled": "Disabled", "users.loggedIn": "Logged in",
        "users.lastLogon": "Last logon", "users.client": "From", "users.since": "Since", "users.type": "Type",
        "users.viewOnly": "Account actions are in the web console.",

        "fw.firewall": "Firewall", "fw.type": "Type", "fw.config": "Level", "fw.nat": "NAT",
        "fw.portMappings": "Port forwards",

        "rt.destination": "Destination", "rt.gateway": "Gateway", "rt.interface": "Interface", "rt.metric": "Metric",
        "rt.origin": "Origin",

        "dns.servers": "DNS servers", "dns.leases": "DHCP leases", "dns.address": "Address", "dns.mac": "MAC",
        "dns.host": "Name",

        "tools.remoteAccess": "Remote access", "tools.reported": "Reported by the device",
        "tools.checked": "Checked {age}", "tools.checkAgain": "Check again", "tools.checking": "Checking…",
        "tools.check": "Check", "tools.open": "Open", "tools.noAnswer": "No answer",
        "tools.noAnswerKind": "{service}: no answer. Access rules, a firewall or a timeout may be the cause.",
        "tools.off": "{service} is off on this device.",
        "tools.loopback": "{service} listens only on this device itself.",
        "tools.notListening": "{service} is on, but nothing is listening.",
        "tools.unknown": "This device doesn't report its remote access. Check it from this Mac to find SSH, Screen Sharing and Remote Desktop.",
        "tools.connectFirst": "Connect to use remote access.",
        "tools.otherAccount": "This device is in another account than this Mac's VPN ({account}). Switch account to reach it.",
        "tools.accountUnverified": "Couldn't confirm that this device is in the same account as this Mac's VPN. You can still try; if it's in another account, it won't answer.",
        "ios.tools.accountUnverified": "Couldn't confirm that this device is in the same account as this {here}'s VPN. You can still try; if it's in another account, it won't answer.",
        "tools.offline": "{device} is offline.", "tools.noAddress": "This device has no VPN address yet.",
        "tools.mayBlock": "Not reachable from this Mac. Access rules or a firewall may block it.",
        "tools.connect": "Connect", "tools.direct": "From this Mac",
        "tools.ping": "Ping", "tools.pingDetail": "Round trips from this Mac or from the Wantastic hub",
        "tools.trace": "Traceroute", "tools.traceDetail": "The path from this Mac to the device",
        "tools.ssh": "SSH terminal", "tools.sshDetail": "The built-in terminal, straight to the device",
        "tools.web": "Web page", "tools.webDetail": "Opens {url} in your browser",
        "tools.webNone": "No web page is known for this device.",
        "tools.webConsole": "Open in the web console", "tools.webConsoleDetail": "The in-console browser works from anywhere",
        "tools.winbox": "Winbox", "tools.winboxDetail": "Opens MikroTik WinBox on {address}",
        "tools.vnc": "Screen Share", "tools.vncDetail": "Opens Screen Sharing. It asks for the password itself.",
        "tools.rdp": "Remote Desktop", "tools.rdpDetail": "Opens Microsoft's Windows App. It asks for the password itself.",
        "tools.nla": "Network Level Authentication required",

        "ping.title": "Ping {device}", "ping.fromMac": "From this Mac", "ping.fromHub": "From the Wantastic hub",
        "ping.packets": "Packets", "ping.start": "Start", "ping.stop": "Stop", "ping.min": "Min", "ping.avg": "Average",
        "ping.max": "Max", "ping.loss": "Loss", "ping.jitter": "Jitter", "ping.copy": "Copy results",
        "ping.noReply": "No reply", "ping.path": "Path: {path}",
        "ping.footerMac": "Packets leave this Mac through its Wantastic tunnel.",
        "ping.footerHub": "The Wantastic hub sends the packets, so this works for devices outside this Mac's tunnel.",
        "ping.failed": "Ping failed: {error}", "ping.rtt": "Round trip", "ping.seq": "Reply",

        "trace.title": "Traceroute to {device}", "trace.overlay": "Through Wantastic",
        "trace.overlayFooter": "WireGuard hides the hops inside the tunnel, so expect 1 or 2 hops. This shows whether the tunnel path is up.",
        "trace.underlay": "Internet path to the device",
        "trace.underlayFooter": "The real path to the device's public address, useful for direct-connection (P2P and NAT) questions.",
        "trace.hop": "Hop", "trace.address": "Address", "trace.name": "Name", "trace.rtt": "Round trips",
        "trace.lookup": "Look up", "trace.unavailable": "Traceroute isn't available on this Mac (error {error}).",
        "trace.unsupported": "Traceroute supports IPv4 addresses only.",
        "trace.noEndpoint": "No public address is known for this device.", "trace.done": "Done",

        "winbox.missing": "WinBox isn't installed", "winbox.get": "Get WinBox", "winbox.copy": "Copy address",
        "winbox.missingBody": "Install MikroTik WinBox for macOS, then try again. Or copy the address into WinBox.",
        "rdp.missing": "Remote Desktop needs Microsoft's Windows App", "rdp.get": "Get Windows App",
        "rdp.missingBody": "Install the free Windows App from the App Store, then try again.",
        "rdp.failed": "Couldn't prepare the Remote Desktop file: {error}",
        "launch.failed": "Couldn't open {target}.",

        "term.title": "New SSH session", "term.user": "User name", "term.port": "Port", "term.auth": "Sign in with",
        "term.password": "Password", "term.key": "Key", "term.savePassword": "Save the password in the Keychain",
        "term.connect": "Connect", "term.connecting": "Connecting to {target}…", "term.connected": "Connected",
        "term.closed": "Connection closed", "term.reconnect": "Reconnect",
        "term.authFailed": "The user name, password or key was not accepted.",
        "term.hostKeyTitle": "Trust this device?",
        "term.hostKeyBody": "This is the first connection to {target}. Check that this fingerprint matches the device's SSH key:",
        "term.trust": "Trust and connect", "term.hostKeyChanged": "The device's identity changed",
        "term.hostKeyChangedBody": "The SSH key of {target} is not the one saved before. Someone may be intercepting the connection, or the device was reinstalled.",
        "term.savedKey": "Saved", "term.newKey": "Now", "term.removeKey": "Remove saved key",
        "term.removeKeyConfirm": "Remove the saved key of {target}? The next connection asks you to trust the device again.",
        "term.unsupported": "This device's SSH server uses older encryption the built-in terminal doesn't support.",
        "term.copyCommand": "Copy ssh command", "term.unreachable": "Couldn't reach {target}: {error}",
        "term.vpnDown": "The VPN disconnected.", "term.closeTitle": "Close this session?",
        "term.closeBody": "The SSH connection to {target} will end.", "term.closeConfirm": "Close",
        "term.generateKey": "Generate key", "term.copyPublicKey": "Copy public key", "term.importKey": "Import key…",
        "term.saveFailed": "Couldn't save the password in the Keychain, so you'll be asked again next time. Get help: https://wantastic.app/docs",
        "term.keyNone": "No key yet", "term.keyRSA": "RSA keys aren't supported by the built-in terminal. Use an Ed25519 key.",
        "term.keyEncrypted": "Passphrase-protected keys aren't supported yet. Import an unencrypted Ed25519 key.",
        "term.keyInvalid": "This file isn't an OpenSSH Ed25519 private key.",
        "term.keyFooter": "Add the public key to ~/.ssh/authorized_keys on the device.",
        "term.pasteTitle": "Paste {count} lines?", "term.paste": "Paste", "term.newSession": "New SSH Session…",
        "term.device": "Device", "term.status": "{state} · {address} · {fingerprint}",
        "term.disconnected": "Disconnected", "term.copy": "Copy", "term.selectAll": "Select All",
        "term.clear": "Clear Scrollback", "term.passwordPrompt": "Password for {target}",

        // iOS (DeviceStrings(device:)): "ios." keys replace the Mac wording;
        // {here} is "iPhone" or "iPad".
        "ios.tools.unknown": "This device doesn't report its remote access. Check it from this {here} to find SSH, Screen Sharing and Remote Desktop.",
        "ios.tools.otherAccount": "This device is in another account than this {here}'s VPN ({account}). Switch account to reach it.",
        "ios.tools.mayBlock": "Not reachable from this {here}. Access rules or a firewall may block it.",
        "ios.tools.direct": "From this {here}",
        "ios.tools.pingDetail": "Round trips from this {here} or from the Wantastic hub",
        "ios.tools.traceDetail": "The path from this {here} to the device",
        "ios.tools.webDetail": "Opens {url} in Wantastic",
        "ios.tools.vncDetail": "Opens your VNC app. It asks for the password itself.",
        "ios.tools.winboxDetail": "Opens this device's Winbox page in the web console",
        "ios.ping.fromMac": "From this {here}",
        "ios.ping.footerMac": "Packets leave this {here} through its Wantastic tunnel.",
        "ios.ping.footerHub": "The Wantastic hub sends the packets, so this works for devices outside this {here}'s tunnel.",
        "ios.trace.unavailable": "Traceroute isn't available on this {here} (error {error}).",
        "section.device": "Device",
        "section.network": "Network",
        "section.remote": "Remote access",
        "common.copyAddress": "Copy address",
        "common.refresh": "Refresh",
        "vnc.noApp": "No screen sharing app on this {here}",
        "vnc.noAppBody": "{here} has no built-in Screen Sharing. Install a VNC app, or copy the address into one.",
        "rdp.getBody": "Remote Desktop on {here} needs Microsoft's free Windows App.",
        "term.keys": "Keys",
        "term.backgroundEnded": "Session ended while Wantastic was in the background.",
        "term.bigger": "Bigger Text",
        "term.smaller": "Smaller Text",
        "term.defaultSize": "Default Size",
        "term.oneSession": "End the open session to {target} first.",
        "key.esc": "Escape",
        "key.ctrl": "Control",
        "key.tab": "Tab",
        "key.up": "Up arrow",
        "key.down": "Down arrow",
        "key.left": "Left arrow",
        "key.right": "Right arrow",
        "key.pipe": "Vertical bar",
        "key.tilde": "Tilde",
        "key.slash": "Slash",
        "key.dash": "Hyphen",
        "key.paste": "Paste",
    ],
    "fr": [
        "tab.overview": "Aperçu", "tab.interfaces": "Interfaces", "tab.wifi": "Wi-Fi", "tab.cellular": "Cellulaire",
        "tab.lan": "LAN", "tab.users": "Utilisateurs", "tab.firewall": "Pare-feu", "tab.routes": "Routes",
        "tab.dns": "DNS et DHCP", "tab.information": "Informations", "tab.tools": "Outils", "tab.more": "Plus",

        "header.online": "En ligne", "header.offline": "Hors ligne",
        "header.shared": "Partagé par {owner} · Lecture seule",
        "header.lastReported": "Dernier rapport {age}", "header.neverReported": "Cet appareil n'a pas encore envoyé ses informations.",
        "header.neverReportedRouterOS": "Cet appareil n'a pas encore envoyé ses informations. Voici ce que RouterOS indique à la place.",
        "header.stale": "Les informations de cet appareil ne sont plus à jour. Dernier rapport {age}.",
        "header.refresh": "Actualiser", "header.refreshing": "Interrogation de l'appareil…",

        "action.ssh": "SSH", "action.vnc": "Partage d'écran", "action.rdp": "Bureau à distance", "action.web": "Page web",
        "action.winbox": "Winbox", "action.ping": "Ping", "action.trace": "Traceroute",
        "action.sshTo": "SSH vers {device}", "action.vncTo": "Partage d'écran avec {device}",
        "action.rdpTo": "Bureau à distance vers {device}",
        "action.newWindow": "Ouvrir dans une nouvelle fenêtre", "action.tools": "Outils",

        "state.loadFailed": "Impossible de charger les informations de cet appareil", "state.tryAgain": "Réessayer",
        "state.noData": "Cet appareil ne fournit pas cette information.", "state.loading": "Chargement…",
        "state.timeout": "La console Wantastic n'a pas répondu à temps.",
        "state.offline": "Non connecté à la console Wantastic.",

        "common.copy": "Copier", "common.copied": "Copié", "common.close": "Fermer", "common.cancel": "Annuler",
        "common.done": "OK", "common.getHelp": "Obtenir de l'aide", "common.on": "Activé", "common.off": "Désactivé",
        "common.yes": "Oui", "common.no": "Non", "common.unknown": "Inconnu", "common.auto": "Auto",
        "common.up": "Actif", "common.down": "Inactif", "common.open": "Ouvert",

        "ov.status": "État", "ov.uptime": "Disponibilité", "ov.traffic": "Trafic", "ov.lastSeen": "Vu pour la dernière fois",
        "ov.cpu": "Processeur", "ov.memory": "Mémoire", "ov.storage": "Stockage", "ov.health": "Santé",
        "ov.speedTest": "Test de débit quotidien", "ov.download": "Réception", "ov.upload": "Envoi", "ov.latency": "Latence",
        "ov.speedTestNote": "Mesuré par l'appareil une fois par jour. Ouvrir cette page ne lance jamais de test.",
        "ov.identity": "Appareil", "ov.manufacturer": "Fabricant", "ov.model": "Modèle", "ov.software": "Logiciel",
        "ov.hardware": "Matériel", "ov.serial": "Numéro de série", "ov.hostname": "Nom d'hôte",
        "ov.addresses": "Adresses", "ov.vpnIP": "Adresse VPN", "ov.publicIP": "Adresse publique",
        "ov.location": "Emplacement", "ov.openMap": "Ouvrir dans Plans",

        "if.name": "Nom", "if.status": "État", "if.ipv4": "IPv4", "if.ipv6": "IPv6", "if.mac": "MAC",
        "if.speed": "Vitesse", "if.traffic": "Reçu / envoyé", "if.rate": "Actuel",

        "wifi.radios": "Radios", "wifi.ssids": "Réseaux", "wifi.stations": "Appareils connectés",
        "wifi.band": "Bande", "wifi.channel": "Canal", "wifi.width": "Largeur", "wifi.power": "Puissance d'émission",
        "wifi.noise": "Bruit", "wifi.utilisation": "Occupation du canal", "wifi.signal": "Signal", "wifi.rate": "Débit",
        "wifi.standard": "Norme", "wifi.hidden": "Masqué", "wifi.noStations": "Aucun appareil connecté.",
        "wifi.radio": "Radio", "wifi.ssid": "Réseau", "wifi.snr": "SNR", "wifi.stationCount": "Appareils",

        "cell.technology": "Technologie", "cell.operator": "Opérateur", "cell.band": "Bande", "cell.cell": "Cellule",
        "cell.imei": "IMEI", "cell.apn": "APN", "cell.carriers": "Porteuses", "cell.temperature": "Température",
        "cell.signal": "Signal", "cell.role": "Rôle", "cell.location": "Position GNSS", "cell.modem": "Modem",

        "lan.title": "Appareils sur ses réseaux", "lan.address": "Adresse", "lan.mac": "MAC", "lan.vendor": "Fabricant",
        "lan.host": "Nom", "lan.interface": "Interface", "lan.lastSeen": "Vu pour la dernière fois", "lan.gateway": "Passerelle",
        "lan.reachable": "Joignable",

        "users.accounts": "Comptes", "users.sessions": "Sessions", "users.admin": "Administrateur",
        "users.standard": "Standard", "users.disabled": "Désactivé", "users.loggedIn": "Connecté",
        "users.lastLogon": "Dernière connexion", "users.client": "Depuis", "users.since": "Depuis le", "users.type": "Type",
        "users.viewOnly": "Les actions sur les comptes se font dans la console web.",

        "fw.firewall": "Pare-feu", "fw.type": "Type", "fw.config": "Niveau", "fw.nat": "NAT",
        "fw.portMappings": "Redirections de ports",

        "rt.destination": "Destination", "rt.gateway": "Passerelle", "rt.interface": "Interface", "rt.metric": "Métrique",
        "rt.origin": "Origine",

        "dns.servers": "Serveurs DNS", "dns.leases": "Baux DHCP", "dns.address": "Adresse", "dns.mac": "MAC",
        "dns.host": "Nom",

        "tools.remoteAccess": "Accès à distance", "tools.reported": "Indiqué par l'appareil",
        "tools.checked": "Vérifié {age}", "tools.checkAgain": "Vérifier à nouveau", "tools.checking": "Vérification…",
        "tools.check": "Vérifier", "tools.open": "Ouvert", "tools.noAnswer": "Pas de réponse",
        "tools.noAnswerKind": "{service} : pas de réponse. Les règles d'accès, un pare-feu ou un délai dépassé peuvent en être la cause.",
        "tools.off": "{service} est désactivé sur cet appareil.",
        "tools.loopback": "{service} n'écoute que sur l'appareil lui-même.",
        "tools.notListening": "{service} est activé, mais rien n'écoute.",
        "tools.unknown": "Cet appareil n'indique pas ses accès à distance. Vérifiez depuis ce Mac pour trouver SSH, le partage d'écran et le Bureau à distance.",
        "tools.connectFirst": "Connectez-vous pour utiliser l'accès à distance.",
        "tools.otherAccount": "Cet appareil est dans un autre compte que le VPN de ce Mac ({account}). Changez de compte pour l'atteindre.",
        "tools.accountUnverified": "Impossible de confirmer que cet appareil est dans le même compte que le VPN de ce Mac. Vous pouvez quand même essayer ; s'il est dans un autre compte, il ne répondra pas.",
        "ios.tools.accountUnverified": "Impossible de confirmer que cet appareil est dans le même compte que le VPN de cet {here}. Vous pouvez quand même essayer ; s'il est dans un autre compte, il ne répondra pas.",
        "tools.offline": "{device} est hors ligne.", "tools.noAddress": "Cet appareil n'a pas encore d'adresse VPN.",
        "tools.mayBlock": "Injoignable depuis ce Mac. Des règles d'accès ou un pare-feu peuvent le bloquer.",
        "tools.connect": "Se connecter", "tools.direct": "Depuis ce Mac",
        "tools.ping": "Ping", "tools.pingDetail": "Allers-retours depuis ce Mac ou depuis le hub Wantastic",
        "tools.trace": "Traceroute", "tools.traceDetail": "Le chemin de ce Mac jusqu'à l'appareil",
        "tools.ssh": "Terminal SSH", "tools.sshDetail": "Le terminal intégré, directement vers l'appareil",
        "tools.web": "Page web", "tools.webDetail": "Ouvre {url} dans votre navigateur",
        "tools.webNone": "Aucune page web connue pour cet appareil.",
        "tools.webConsole": "Ouvrir dans la console web", "tools.webConsoleDetail": "Le navigateur de la console fonctionne de partout",
        "tools.winbox": "Winbox", "tools.winboxDetail": "Ouvre MikroTik WinBox sur {address}",
        "tools.vnc": "Partage d'écran", "tools.vncDetail": "Ouvre Partage d'écran, qui demande lui-même le mot de passe.",
        "tools.rdp": "Bureau à distance", "tools.rdpDetail": "Ouvre Windows App de Microsoft, qui demande lui-même le mot de passe.",
        "tools.nla": "Authentification au niveau du réseau requise",

        "ping.title": "Ping {device}", "ping.fromMac": "Depuis ce Mac", "ping.fromHub": "Depuis le hub Wantastic",
        "ping.packets": "Paquets", "ping.start": "Démarrer", "ping.stop": "Arrêter", "ping.min": "Min", "ping.avg": "Moyenne",
        "ping.max": "Max", "ping.loss": "Perte", "ping.jitter": "Gigue", "ping.copy": "Copier les résultats",
        "ping.noReply": "Pas de réponse", "ping.path": "Chemin : {path}",
        "ping.footerMac": "Les paquets quittent ce Mac par son tunnel Wantastic.",
        "ping.footerHub": "Le hub Wantastic envoie les paquets : cela fonctionne aussi pour les appareils hors du tunnel de ce Mac.",
        "ping.failed": "Échec du ping : {error}", "ping.rtt": "Aller-retour", "ping.seq": "Réponse",

        "trace.title": "Traceroute vers {device}", "trace.overlay": "Par Wantastic",
        "trace.overlayFooter": "WireGuard masque les sauts à l'intérieur du tunnel : attendez-vous à 1 ou 2 sauts. Cela montre si le chemin du tunnel fonctionne.",
        "trace.underlay": "Chemin Internet vers l'appareil",
        "trace.underlayFooter": "Le vrai chemin vers l'adresse publique de l'appareil, utile pour les questions de connexion directe (P2P et NAT).",
        "trace.hop": "Saut", "trace.address": "Adresse", "trace.name": "Nom", "trace.rtt": "Allers-retours",
        "trace.lookup": "Rechercher", "trace.unavailable": "Traceroute n'est pas disponible sur ce Mac (erreur {error}).",
        "trace.unsupported": "Traceroute ne prend en charge que les adresses IPv4.",
        "trace.noEndpoint": "Aucune adresse publique connue pour cet appareil.", "trace.done": "Terminé",

        "winbox.missing": "WinBox n'est pas installé", "winbox.get": "Obtenir WinBox", "winbox.copy": "Copier l'adresse",
        "winbox.missingBody": "Installez MikroTik WinBox pour macOS, puis réessayez. Ou copiez l'adresse dans WinBox.",
        "rdp.missing": "Le Bureau à distance nécessite Windows App de Microsoft", "rdp.get": "Obtenir Windows App",
        "rdp.missingBody": "Installez l'app gratuite Windows App depuis l'App Store, puis réessayez.",
        "rdp.failed": "Impossible de préparer le fichier Bureau à distance : {error}",
        "launch.failed": "Impossible d'ouvrir {target}.",

        "term.title": "Nouvelle session SSH", "term.user": "Nom d'utilisateur", "term.port": "Port", "term.auth": "Se connecter avec",
        "term.password": "Mot de passe", "term.key": "Clé", "term.savePassword": "Enregistrer le mot de passe dans le trousseau",
        "term.connect": "Se connecter", "term.connecting": "Connexion à {target}…", "term.connected": "Connecté",
        "term.closed": "Connexion fermée", "term.reconnect": "Se reconnecter",
        "term.authFailed": "Le nom d'utilisateur, le mot de passe ou la clé n'a pas été accepté.",
        "term.hostKeyTitle": "Faire confiance à cet appareil ?",
        "term.hostKeyBody": "C'est la première connexion à {target}. Vérifiez que cette empreinte correspond à la clé SSH de l'appareil :",
        "term.trust": "Faire confiance et se connecter", "term.hostKeyChanged": "L'identité de l'appareil a changé",
        "term.hostKeyChangedBody": "La clé SSH de {target} n'est pas celle enregistrée auparavant. Quelqu'un intercepte peut-être la connexion, ou l'appareil a été réinstallé.",
        "term.savedKey": "Enregistrée", "term.newKey": "Actuelle", "term.removeKey": "Supprimer la clé enregistrée",
        "term.removeKeyConfirm": "Supprimer la clé enregistrée de {target} ? La prochaine connexion vous demandera à nouveau de faire confiance à l'appareil.",
        "term.unsupported": "Le serveur SSH de cet appareil utilise un chiffrement ancien que le terminal intégré ne prend pas en charge.",
        "term.copyCommand": "Copier la commande ssh", "term.unreachable": "Impossible de joindre {target} : {error}",
        "term.vpnDown": "Le VPN s'est déconnecté.", "term.closeTitle": "Fermer cette session ?",
        "term.closeBody": "La connexion SSH à {target} va se terminer.", "term.closeConfirm": "Fermer",
        "term.generateKey": "Générer une clé", "term.copyPublicKey": "Copier la clé publique", "term.importKey": "Importer une clé…",
        "term.saveFailed": "Impossible d'enregistrer le mot de passe dans le trousseau ; il vous sera redemandé la prochaine fois. Aide : https://wantastic.app/docs",
        "term.keyNone": "Pas encore de clé", "term.keyRSA": "Les clés RSA ne sont pas prises en charge par le terminal intégré. Utilisez une clé Ed25519.",
        "term.keyEncrypted": "Les clés protégées par une phrase secrète ne sont pas encore prises en charge. Importez une clé Ed25519 non chiffrée.",
        "term.keyInvalid": "Ce fichier n'est pas une clé privée OpenSSH Ed25519.",
        "term.keyFooter": "Ajoutez la clé publique à ~/.ssh/authorized_keys sur l'appareil.",
        "term.pasteTitle": "Coller {count} lignes ?", "term.paste": "Coller", "term.newSession": "Nouvelle session SSH…",
        "term.device": "Appareil", "term.status": "{state} · {address} · {fingerprint}",
        "term.disconnected": "Déconnecté", "term.copy": "Copier", "term.selectAll": "Tout sélectionner",
        "term.clear": "Effacer l'historique", "term.passwordPrompt": "Mot de passe pour {target}",

        // iOS (DeviceStrings(device:)): "ios." keys replace the Mac wording;
        // {here} is "iPhone" or "iPad".
        "ios.tools.unknown": "Cet appareil n'indique pas ses accès à distance. Vérifiez depuis cet {here} pour trouver SSH, le partage d'écran et le Bureau à distance.",
        "ios.tools.otherAccount": "Cet appareil est dans un autre compte que le VPN de cet {here} ({account}). Changez de compte pour l'atteindre.",
        "ios.tools.mayBlock": "Injoignable depuis cet {here}. Des règles d'accès ou un pare-feu peuvent le bloquer.",
        "ios.tools.direct": "Depuis cet {here}",
        "ios.tools.pingDetail": "Allers-retours depuis cet {here} ou depuis le hub Wantastic",
        "ios.tools.traceDetail": "Le chemin de cet {here} jusqu'à l'appareil",
        "ios.tools.webDetail": "Ouvre {url} dans Wantastic",
        "ios.tools.vncDetail": "Ouvre votre app VNC, qui demande elle-même le mot de passe.",
        "ios.tools.winboxDetail": "Ouvre la page Winbox de cet appareil dans la console web",
        "ios.ping.fromMac": "Depuis cet {here}",
        "ios.ping.footerMac": "Les paquets quittent cet {here} par son tunnel Wantastic.",
        "ios.ping.footerHub": "Le hub Wantastic envoie les paquets : cela fonctionne aussi pour les appareils hors du tunnel de cet {here}.",
        "ios.trace.unavailable": "Traceroute n'est pas disponible sur cet {here} (erreur {error}).",
        "section.device": "Appareil",
        "section.network": "Réseau",
        "section.remote": "Accès à distance",
        "common.copyAddress": "Copier l'adresse",
        "common.refresh": "Actualiser",
        "vnc.noApp": "Aucune app de partage d'écran sur cet {here}",
        "vnc.noAppBody": "L'{here} n'a pas de partage d'écran intégré. Installez une app VNC, ou copiez-y l'adresse.",
        "rdp.getBody": "Le Bureau à distance sur {here} nécessite la Windows App gratuite de Microsoft.",
        "term.keys": "Touches",
        "term.backgroundEnded": "La session s'est terminée pendant que Wantastic était en arrière-plan.",
        "term.bigger": "Texte plus grand",
        "term.smaller": "Texte plus petit",
        "term.defaultSize": "Taille par défaut",
        "term.oneSession": "Fermez d'abord la session ouverte vers {target}.",
        "key.esc": "Échap",
        "key.ctrl": "Contrôle",
        "key.tab": "Tabulation",
        "key.up": "Flèche haut",
        "key.down": "Flèche bas",
        "key.left": "Flèche gauche",
        "key.right": "Flèche droite",
        "key.pipe": "Barre verticale",
        "key.tilde": "Tilde",
        "key.slash": "Barre oblique",
        "key.dash": "Trait d'union",
        "key.paste": "Coller",
    ],
    "ar": [
        "tab.overview": "نظرة عامة", "tab.interfaces": "الواجهات", "tab.wifi": "Wi-Fi", "tab.cellular": "الشبكة الخلوية",
        "tab.lan": "LAN", "tab.users": "المستخدمون", "tab.firewall": "جدار الحماية", "tab.routes": "المسارات",
        "tab.dns": "DNS و DHCP", "tab.information": "المعلومات", "tab.tools": "الأدوات", "tab.more": "المزيد",

        "header.online": "متصل", "header.offline": "غير متصل",
        "header.shared": "مشارَك من {owner} · للعرض فقط",
        "header.lastReported": "آخر تقرير {age}", "header.neverReported": "لم يرسل هذا الجهاز بياناته بعد.",
        "header.neverReportedRouterOS": "لم يرسل هذا الجهاز بياناته بعد. إليك ما يعرضه RouterOS بدلًا من ذلك.",
        "header.stale": "بيانات هذا الجهاز قديمة. آخر تقرير {age}.",
        "header.refresh": "تحديث", "header.refreshing": "جارٍ سؤال الجهاز…",

        "action.ssh": "SSH", "action.vnc": "مشاركة الشاشة", "action.rdp": "سطح المكتب البعيد", "action.web": "صفحة الويب",
        "action.winbox": "Winbox", "action.ping": "Ping", "action.trace": "تتبع المسار",
        "action.sshTo": "SSH إلى {device}", "action.vncTo": "مشاركة الشاشة مع {device}",
        "action.rdpTo": "سطح المكتب البعيد إلى {device}",
        "action.newWindow": "فتح في نافذة جديدة", "action.tools": "الأدوات",

        "state.loadFailed": "تعذّر تحميل بيانات هذا الجهاز", "state.tryAgain": "أعد المحاولة",
        "state.noData": "لا يرسل هذا الجهاز هذه المعلومات.", "state.loading": "جارٍ التحميل…",
        "state.timeout": "لم تُجب وحدة تحكم Wantastic في الوقت المحدد.",
        "state.offline": "غير متصل بوحدة تحكم Wantastic.",

        "common.copy": "نسخ", "common.copied": "تم النسخ", "common.close": "إغلاق", "common.cancel": "إلغاء",
        "common.done": "تم", "common.getHelp": "الحصول على المساعدة", "common.on": "مفعّل", "common.off": "معطّل",
        "common.yes": "نعم", "common.no": "لا", "common.unknown": "غير معروف", "common.auto": "تلقائي",
        "common.up": "يعمل", "common.down": "متوقف", "common.open": "مفتوح",

        "ov.status": "الحالة", "ov.uptime": "مدة التشغيل", "ov.traffic": "حركة البيانات", "ov.lastSeen": "آخر ظهور",
        "ov.cpu": "المعالج", "ov.memory": "الذاكرة", "ov.storage": "التخزين", "ov.health": "الحالة الصحية",
        "ov.speedTest": "اختبار السرعة اليومي", "ov.download": "التنزيل", "ov.upload": "الرفع", "ov.latency": "زمن الاستجابة",
        "ov.speedTestNote": "يقيسه الجهاز مرة في اليوم. فتح هذه الصفحة لا يبدأ اختبارًا أبدًا.",
        "ov.identity": "الجهاز", "ov.manufacturer": "الشركة المصنّعة", "ov.model": "الطراز", "ov.software": "البرنامج",
        "ov.hardware": "العتاد", "ov.serial": "الرقم التسلسلي", "ov.hostname": "اسم المضيف",
        "ov.addresses": "العناوين", "ov.vpnIP": "عنوان VPN", "ov.publicIP": "العنوان العام",
        "ov.location": "الموقع", "ov.openMap": "فتح في الخرائط",

        "if.name": "الاسم", "if.status": "الحالة", "if.ipv4": "IPv4", "if.ipv6": "IPv6", "if.mac": "MAC",
        "if.speed": "السرعة", "if.traffic": "المستلَم / المرسَل", "if.rate": "الآن",

        "wifi.radios": "أجهزة الراديو", "wifi.ssids": "الشبكات", "wifi.stations": "الأجهزة المتصلة",
        "wifi.band": "النطاق", "wifi.channel": "القناة", "wifi.width": "العرض", "wifi.power": "قدرة الإرسال",
        "wifi.noise": "الضوضاء", "wifi.utilisation": "استخدام القناة", "wifi.signal": "الإشارة", "wifi.rate": "المعدل",
        "wifi.standard": "المعيار", "wifi.hidden": "مخفية", "wifi.noStations": "لا توجد أجهزة متصلة.",
        "wifi.radio": "الراديو", "wifi.ssid": "الشبكة", "wifi.snr": "SNR", "wifi.stationCount": "الأجهزة",

        "cell.technology": "التقنية", "cell.operator": "المشغّل", "cell.band": "النطاق", "cell.cell": "الخلية",
        "cell.imei": "IMEI", "cell.apn": "APN", "cell.carriers": "الحوامل", "cell.temperature": "درجة الحرارة",
        "cell.signal": "الإشارة", "cell.role": "الدور", "cell.location": "موقع GNSS", "cell.modem": "المودم",

        "lan.title": "الأجهزة على شبكاته", "lan.address": "العنوان", "lan.mac": "MAC", "lan.vendor": "الشركة المصنّعة",
        "lan.host": "الاسم", "lan.interface": "الواجهة", "lan.lastSeen": "آخر ظهور", "lan.gateway": "البوابة",
        "lan.reachable": "قابل للوصول",

        "users.accounts": "الحسابات", "users.sessions": "الجلسات", "users.admin": "مسؤول",
        "users.standard": "عادي", "users.disabled": "معطّل", "users.loggedIn": "مسجّل الدخول",
        "users.lastLogon": "آخر تسجيل دخول", "users.client": "من", "users.since": "منذ", "users.type": "النوع",
        "users.viewOnly": "إجراءات الحسابات متاحة في وحدة التحكم على الويب.",

        "fw.firewall": "جدار الحماية", "fw.type": "النوع", "fw.config": "المستوى", "fw.nat": "NAT",
        "fw.portMappings": "إعادة توجيه المنافذ",

        "rt.destination": "الوجهة", "rt.gateway": "البوابة", "rt.interface": "الواجهة", "rt.metric": "المقياس",
        "rt.origin": "المصدر",

        "dns.servers": "خوادم DNS", "dns.leases": "عقود DHCP", "dns.address": "العنوان", "dns.mac": "MAC",
        "dns.host": "الاسم",

        "tools.remoteAccess": "الوصول عن بُعد", "tools.reported": "أبلغ عنه الجهاز",
        "tools.checked": "تم الفحص {age}", "tools.checkAgain": "افحص مجددًا", "tools.checking": "جارٍ الفحص…",
        "tools.check": "افحص", "tools.open": "مفتوح", "tools.noAnswer": "لا رد",
        "tools.noAnswerKind": "{service}: لا رد. قد يكون السبب قواعد الوصول أو جدار حماية أو انتهاء المهلة.",
        "tools.off": "{service} معطّل على هذا الجهاز.",
        "tools.loopback": "{service} يستمع على الجهاز نفسه فقط.",
        "tools.notListening": "{service} مفعّل، لكن لا شيء يستمع.",
        "tools.unknown": "لا يبلغ هذا الجهاز عن الوصول عن بُعد. افحصه من هذا الـ Mac للعثور على SSH ومشاركة الشاشة وسطح المكتب البعيد.",
        "tools.connectFirst": "اتصل لاستخدام الوصول عن بُعد.",
        "tools.otherAccount": "هذا الجهاز في حساب غير حساب VPN على هذا الـ Mac ({account}). بدّل الحساب للوصول إليه.",
        "tools.accountUnverified": "تعذّر التأكد من أن هذا الجهاز في نفس حساب VPN على هذا الـ Mac. يمكنك المحاولة على أي حال؛ إن كان في حساب آخر فلن يستجيب.",
        "ios.tools.accountUnverified": "تعذّر التأكد من أن هذا الجهاز في نفس حساب VPN على هذا الـ {here}. يمكنك المحاولة على أي حال؛ إن كان في حساب آخر فلن يستجيب.",
        "tools.offline": "{device} غير متصل.", "tools.noAddress": "ليس لهذا الجهاز عنوان VPN بعد.",
        "tools.mayBlock": "لا يمكن الوصول إليه من هذا الـ Mac. قد تحجبه قواعد الوصول أو جدار حماية.",
        "tools.connect": "اتصال", "tools.direct": "من هذا الـ Mac",
        "tools.ping": "Ping", "tools.pingDetail": "رحلات ذهاب وعودة من هذا الـ Mac أو من محور Wantastic",
        "tools.trace": "تتبع المسار", "tools.traceDetail": "المسار من هذا الـ Mac إلى الجهاز",
        "tools.ssh": "طرفية SSH", "tools.sshDetail": "الطرفية المدمجة، مباشرة إلى الجهاز",
        "tools.web": "صفحة الويب", "tools.webDetail": "يفتح {url} في متصفحك",
        "tools.webNone": "لا توجد صفحة ويب معروفة لهذا الجهاز.",
        "tools.webConsole": "فتح في وحدة التحكم على الويب", "tools.webConsoleDetail": "متصفح وحدة التحكم يعمل من أي مكان",
        "tools.winbox": "Winbox", "tools.winboxDetail": "يفتح MikroTik WinBox على {address}",
        "tools.vnc": "مشاركة الشاشة", "tools.vncDetail": "يفتح تطبيق مشاركة الشاشة، وهو يطلب كلمة السر بنفسه.",
        "tools.rdp": "سطح المكتب البعيد", "tools.rdpDetail": "يفتح Windows App من Microsoft، وهو يطلب كلمة السر بنفسه.",
        "tools.nla": "مطلوب التحقق على مستوى الشبكة",

        "ping.title": "Ping إلى {device}", "ping.fromMac": "من هذا الـ Mac", "ping.fromHub": "من محور Wantastic",
        "ping.packets": "الحزم", "ping.start": "ابدأ", "ping.stop": "أوقف", "ping.min": "الأدنى", "ping.avg": "المتوسط",
        "ping.max": "الأقصى", "ping.loss": "الفقد", "ping.jitter": "التذبذب", "ping.copy": "نسخ النتائج",
        "ping.noReply": "لا رد", "ping.path": "المسار: {path}",
        "ping.footerMac": "تغادر الحزم هذا الـ Mac عبر نفق Wantastic الخاص به.",
        "ping.footerHub": "يرسل محور Wantastic الحزم، لذا يعمل هذا مع الأجهزة خارج نفق هذا الـ Mac.",
        "ping.failed": "فشل Ping: {error}", "ping.rtt": "زمن الذهاب والعودة", "ping.seq": "الرد",

        "trace.title": "تتبع المسار إلى {device}", "trace.overlay": "عبر Wantastic",
        "trace.overlayFooter": "يُخفي WireGuard القفزات داخل النفق، فتوقّع قفزة أو قفزتين. يبيّن هذا ما إذا كان مسار النفق يعمل.",
        "trace.underlay": "مسار الإنترنت إلى الجهاز",
        "trace.underlayFooter": "المسار الحقيقي إلى العنوان العام للجهاز، مفيد لأسئلة الاتصال المباشر (P2P و NAT).",
        "trace.hop": "القفزة", "trace.address": "العنوان", "trace.name": "الاسم", "trace.rtt": "أزمنة الذهاب والعودة",
        "trace.lookup": "بحث", "trace.unavailable": "تتبع المسار غير متاح على هذا الـ Mac (الخطأ {error}).",
        "trace.unsupported": "يدعم تتبع المسار عناوين IPv4 فقط.",
        "trace.noEndpoint": "لا يوجد عنوان عام معروف لهذا الجهاز.", "trace.done": "اكتمل",

        "winbox.missing": "WinBox غير مثبّت", "winbox.get": "احصل على WinBox", "winbox.copy": "نسخ العنوان",
        "winbox.missingBody": "ثبّت MikroTik WinBox لنظام macOS ثم أعد المحاولة، أو انسخ العنوان إلى WinBox.",
        "rdp.missing": "يحتاج سطح المكتب البعيد إلى Windows App من Microsoft", "rdp.get": "احصل على Windows App",
        "rdp.missingBody": "ثبّت تطبيق Windows App المجاني من App Store ثم أعد المحاولة.",
        "rdp.failed": "تعذّر تجهيز ملف سطح المكتب البعيد: {error}",
        "launch.failed": "تعذّر فتح {target}.",

        "term.title": "جلسة SSH جديدة", "term.user": "اسم المستخدم", "term.port": "المنفذ", "term.auth": "تسجيل الدخول باستخدام",
        "term.password": "كلمة السر", "term.key": "مفتاح", "term.savePassword": "حفظ كلمة السر في سلسلة المفاتيح",
        "term.connect": "اتصال", "term.connecting": "جارٍ الاتصال بـ {target}…", "term.connected": "متصل",
        "term.closed": "أُغلق الاتصال", "term.reconnect": "إعادة الاتصال",
        "term.authFailed": "لم يُقبل اسم المستخدم أو كلمة السر أو المفتاح.",
        "term.hostKeyTitle": "هل تثق بهذا الجهاز؟",
        "term.hostKeyBody": "هذا أول اتصال بـ {target}. تحقّق من أن هذه البصمة تطابق مفتاح SSH للجهاز:",
        "term.trust": "ثق واتصل", "term.hostKeyChanged": "تغيّرت هوية الجهاز",
        "term.hostKeyChangedBody": "مفتاح SSH لـ {target} ليس المفتاح المحفوظ سابقًا. ربما يعترض أحدهم الاتصال، أو أُعيد تثبيت الجهاز.",
        "term.savedKey": "المحفوظ", "term.newKey": "الحالي", "term.removeKey": "إزالة المفتاح المحفوظ",
        "term.removeKeyConfirm": "إزالة المفتاح المحفوظ لـ {target}؟ سيطلب الاتصال التالي منك الوثوق بالجهاز مجددًا.",
        "term.unsupported": "يستخدم خادم SSH على هذا الجهاز تشفيرًا قديمًا لا تدعمه الطرفية المدمجة.",
        "term.copyCommand": "نسخ أمر ssh", "term.unreachable": "تعذّر الوصول إلى {target}: {error}",
        "term.vpnDown": "انقطع اتصال VPN.", "term.closeTitle": "إغلاق هذه الجلسة؟",
        "term.closeBody": "سينتهي اتصال SSH بـ {target}.", "term.closeConfirm": "إغلاق",
        "term.generateKey": "إنشاء مفتاح", "term.copyPublicKey": "نسخ المفتاح العام", "term.importKey": "استيراد مفتاح…",
        "term.saveFailed": "تعذّر حفظ كلمة المرور في سلسلة المفاتيح، لذا ستُطلب منك مجددًا في المرة القادمة. مساعدة: https://wantastic.app/docs",
        "term.keyNone": "لا يوجد مفتاح بعد", "term.keyRSA": "لا تدعم الطرفية المدمجة مفاتيح RSA. استخدم مفتاح Ed25519.",
        "term.keyEncrypted": "المفاتيح المحمية بعبارة مرور غير مدعومة بعد. استورد مفتاح Ed25519 غير مشفّر.",
        "term.keyInvalid": "هذا الملف ليس مفتاحًا خاصًا من نوع OpenSSH Ed25519.",
        "term.keyFooter": "أضف المفتاح العام إلى ~/.ssh/authorized_keys على الجهاز.",
        "term.pasteTitle": "لصق {count} سطرًا؟", "term.paste": "لصق", "term.newSession": "جلسة SSH جديدة…",
        "term.device": "الجهاز", "term.status": "{state} · {address} · {fingerprint}",
        "term.disconnected": "غير متصل", "term.copy": "نسخ", "term.selectAll": "تحديد الكل",
        "term.clear": "مسح السجل", "term.passwordPrompt": "كلمة السر لـ {target}",

        // iOS (DeviceStrings(device:)): "ios." keys replace the Mac wording;
        // {here} is "iPhone" or "iPad".
        "ios.tools.unknown": "لا يبلغ هذا الجهاز عن الوصول عن بُعد. افحصه من هذا الـ {here} للعثور على SSH ومشاركة الشاشة وسطح المكتب البعيد.",
        "ios.tools.otherAccount": "هذا الجهاز في حساب غير حساب VPN على هذا الـ {here} ({account}). بدّل الحساب للوصول إليه.",
        "ios.tools.mayBlock": "لا يمكن الوصول إليه من هذا الـ {here}. قد تحجبه قواعد الوصول أو جدار حماية.",
        "ios.tools.direct": "من هذا الـ {here}",
        "ios.tools.pingDetail": "رحلات ذهاب وعودة من هذا الـ {here} أو من محور Wantastic",
        "ios.tools.traceDetail": "المسار من هذا الـ {here} إلى الجهاز",
        "ios.tools.webDetail": "يفتح {url} في Wantastic",
        "ios.tools.vncDetail": "يفتح تطبيق VNC لديك، وهو يطلب كلمة السر بنفسه.",
        "ios.tools.winboxDetail": "يفتح صفحة Winbox لهذا الجهاز في وحدة التحكم على الويب",
        "ios.ping.fromMac": "من هذا الـ {here}",
        "ios.ping.footerMac": "تغادر الحزم هذا الـ {here} عبر نفق Wantastic الخاص به.",
        "ios.ping.footerHub": "يرسل محور Wantastic الحزم، لذا يعمل هذا مع الأجهزة خارج نفق هذا الـ {here}.",
        "ios.trace.unavailable": "تتبع المسار غير متاح على هذا الـ {here} (الخطأ {error}).",
        "section.device": "الجهاز",
        "section.network": "الشبكة",
        "section.remote": "الوصول عن بُعد",
        "common.copyAddress": "نسخ العنوان",
        "common.refresh": "تحديث",
        "vnc.noApp": "لا يوجد تطبيق لمشاركة الشاشة على هذا الـ {here}",
        "vnc.noAppBody": "لا يتضمن الـ {here} مشاركة الشاشة. ثبّت تطبيق VNC، أو انسخ العنوان إليه.",
        "rdp.getBody": "يحتاج سطح المكتب البعيد على الـ {here} إلى تطبيق Windows App المجاني من Microsoft.",
        "term.keys": "المفاتيح",
        "term.backgroundEnded": "انتهت الجلسة بينما كان Wantastic في الخلفية.",
        "term.bigger": "نص أكبر",
        "term.smaller": "نص أصغر",
        "term.defaultSize": "الحجم الافتراضي",
        "term.oneSession": "أنهِ الجلسة المفتوحة مع {target} أولاً.",
        "key.esc": "Escape",
        "key.ctrl": "Control",
        "key.tab": "Tab",
        "key.up": "سهم لأعلى",
        "key.down": "سهم لأسفل",
        "key.left": "سهم لليسار",
        "key.right": "سهم لليمين",
        "key.pipe": "شريط عمودي",
        "key.tilde": "تلدة",
        "key.slash": "شرطة مائلة",
        "key.dash": "واصلة",
        "key.paste": "لصق",
    ],
    "es": [
        "tab.overview": "Resumen", "tab.interfaces": "Interfaces", "tab.wifi": "Wi-Fi", "tab.cellular": "Celular",
        "tab.lan": "LAN", "tab.users": "Usuarios", "tab.firewall": "Cortafuegos", "tab.routes": "Rutas",
        "tab.dns": "DNS y DHCP", "tab.information": "Información", "tab.tools": "Herramientas", "tab.more": "Más",

        "header.online": "En línea", "header.offline": "Sin conexión",
        "header.shared": "Compartido por {owner} · Solo lectura",
        "header.lastReported": "Último informe {age}", "header.neverReported": "Este dispositivo aún no ha enviado sus datos.",
        "header.neverReportedRouterOS": "Este dispositivo aún no ha enviado sus datos. Esto es lo que informa RouterOS en su lugar.",
        "header.stale": "Los datos de este dispositivo están desactualizados. Último informe {age}.",
        "header.refresh": "Actualizar", "header.refreshing": "Consultando el dispositivo…",

        "action.ssh": "SSH", "action.vnc": "Compartir pantalla", "action.rdp": "Escritorio remoto", "action.web": "Página web",
        "action.winbox": "Winbox", "action.ping": "Ping", "action.trace": "Traceroute",
        "action.sshTo": "SSH a {device}", "action.vncTo": "Compartir pantalla con {device}",
        "action.rdpTo": "Escritorio remoto a {device}",
        "action.newWindow": "Abrir en una ventana nueva", "action.tools": "Herramientas",

        "state.loadFailed": "No se pudieron cargar los datos de este dispositivo", "state.tryAgain": "Reintentar",
        "state.noData": "Este dispositivo no informa estos datos.", "state.loading": "Cargando…",
        "state.timeout": "La consola de Wantastic no respondió a tiempo.",
        "state.offline": "Sin conexión con la consola de Wantastic.",

        "common.copy": "Copiar", "common.copied": "Copiado", "common.close": "Cerrar", "common.cancel": "Cancelar",
        "common.done": "Listo", "common.getHelp": "Obtener ayuda", "common.on": "Activado", "common.off": "Desactivado",
        "common.yes": "Sí", "common.no": "No", "common.unknown": "Desconocido", "common.auto": "Auto",
        "common.up": "Activa", "common.down": "Inactiva", "common.open": "Abierto",

        "ov.status": "Estado", "ov.uptime": "Tiempo activo", "ov.traffic": "Tráfico", "ov.lastSeen": "Visto por última vez",
        "ov.cpu": "CPU", "ov.memory": "Memoria", "ov.storage": "Almacenamiento", "ov.health": "Salud",
        "ov.speedTest": "Prueba de velocidad diaria", "ov.download": "Descarga", "ov.upload": "Subida", "ov.latency": "Latencia",
        "ov.speedTestNote": "La mide el dispositivo una vez al día. Abrir esta página nunca inicia una prueba.",
        "ov.identity": "Dispositivo", "ov.manufacturer": "Fabricante", "ov.model": "Modelo", "ov.software": "Software",
        "ov.hardware": "Hardware", "ov.serial": "Número de serie", "ov.hostname": "Nombre de host",
        "ov.addresses": "Direcciones", "ov.vpnIP": "Dirección VPN", "ov.publicIP": "Dirección pública",
        "ov.location": "Ubicación", "ov.openMap": "Abrir en Mapas",

        "if.name": "Nombre", "if.status": "Estado", "if.ipv4": "IPv4", "if.ipv6": "IPv6", "if.mac": "MAC",
        "if.speed": "Velocidad", "if.traffic": "Recibido / enviado", "if.rate": "Ahora",

        "wifi.radios": "Radios", "wifi.ssids": "Redes", "wifi.stations": "Dispositivos conectados",
        "wifi.band": "Banda", "wifi.channel": "Canal", "wifi.width": "Ancho", "wifi.power": "Potencia de transmisión",
        "wifi.noise": "Ruido", "wifi.utilisation": "Uso del canal", "wifi.signal": "Señal", "wifi.rate": "Velocidad",
        "wifi.standard": "Estándar", "wifi.hidden": "Oculta", "wifi.noStations": "No hay dispositivos conectados.",
        "wifi.radio": "Radio", "wifi.ssid": "Red", "wifi.snr": "SNR", "wifi.stationCount": "Dispositivos",

        "cell.technology": "Tecnología", "cell.operator": "Operador", "cell.band": "Banda", "cell.cell": "Celda",
        "cell.imei": "IMEI", "cell.apn": "APN", "cell.carriers": "Portadoras", "cell.temperature": "Temperatura",
        "cell.signal": "Señal", "cell.role": "Función", "cell.location": "Ubicación GNSS", "cell.modem": "Módem",

        "lan.title": "Dispositivos en sus redes", "lan.address": "Dirección", "lan.mac": "MAC", "lan.vendor": "Fabricante",
        "lan.host": "Nombre", "lan.interface": "Interfaz", "lan.lastSeen": "Visto por última vez", "lan.gateway": "Puerta de enlace",
        "lan.reachable": "Accesible",

        "users.accounts": "Cuentas", "users.sessions": "Sesiones", "users.admin": "Administrador",
        "users.standard": "Estándar", "users.disabled": "Desactivada", "users.loggedIn": "Con sesión iniciada",
        "users.lastLogon": "Último inicio de sesión", "users.client": "Desde", "users.since": "Desde el", "users.type": "Tipo",
        "users.viewOnly": "Las acciones sobre las cuentas están en la consola web.",

        "fw.firewall": "Cortafuegos", "fw.type": "Tipo", "fw.config": "Nivel", "fw.nat": "NAT",
        "fw.portMappings": "Redirecciones de puertos",

        "rt.destination": "Destino", "rt.gateway": "Puerta de enlace", "rt.interface": "Interfaz", "rt.metric": "Métrica",
        "rt.origin": "Origen",

        "dns.servers": "Servidores DNS", "dns.leases": "Concesiones DHCP", "dns.address": "Dirección", "dns.mac": "MAC",
        "dns.host": "Nombre",

        "tools.remoteAccess": "Acceso remoto", "tools.reported": "Informado por el dispositivo",
        "tools.checked": "Comprobado {age}", "tools.checkAgain": "Comprobar de nuevo", "tools.checking": "Comprobando…",
        "tools.check": "Comprobar", "tools.open": "Abierto", "tools.noAnswer": "Sin respuesta",
        "tools.noAnswerKind": "{service}: sin respuesta. Puede deberse a las reglas de acceso, a un cortafuegos o a un tiempo de espera.",
        "tools.off": "{service} está desactivado en este dispositivo.",
        "tools.loopback": "{service} solo escucha en el propio dispositivo.",
        "tools.notListening": "{service} está activado, pero nada escucha.",
        "tools.unknown": "Este dispositivo no informa su acceso remoto. Compruébalo desde este Mac para encontrar SSH, Compartir pantalla y Escritorio remoto.",
        "tools.connectFirst": "Conéctate para usar el acceso remoto.",
        "tools.otherAccount": "Este dispositivo está en otra cuenta distinta de la VPN de este Mac ({account}). Cambia de cuenta para llegar a él.",
        "tools.accountUnverified": "No se pudo confirmar que este dispositivo esté en la misma cuenta que la VPN de este Mac. Puedes intentarlo igualmente; si está en otra cuenta, no responderá.",
        "ios.tools.accountUnverified": "No se pudo confirmar que este dispositivo esté en la misma cuenta que la VPN de este {here}. Puedes intentarlo igualmente; si está en otra cuenta, no responderá.",
        "tools.offline": "{device} está sin conexión.", "tools.noAddress": "Este dispositivo aún no tiene dirección VPN.",
        "tools.mayBlock": "No se puede llegar desde este Mac. Las reglas de acceso o un cortafuegos pueden bloquearlo.",
        "tools.connect": "Conectar", "tools.direct": "Desde este Mac",
        "tools.ping": "Ping", "tools.pingDetail": "Idas y vueltas desde este Mac o desde el hub de Wantastic",
        "tools.trace": "Traceroute", "tools.traceDetail": "La ruta desde este Mac hasta el dispositivo",
        "tools.ssh": "Terminal SSH", "tools.sshDetail": "La terminal integrada, directa al dispositivo",
        "tools.web": "Página web", "tools.webDetail": "Abre {url} en tu navegador",
        "tools.webNone": "No se conoce ninguna página web de este dispositivo.",
        "tools.webConsole": "Abrir en la consola web", "tools.webConsoleDetail": "El navegador de la consola funciona desde cualquier lugar",
        "tools.winbox": "Winbox", "tools.winboxDetail": "Abre MikroTik WinBox en {address}",
        "tools.vnc": "Compartir pantalla", "tools.vncDetail": "Abre Compartir pantalla, que pide la contraseña por sí mismo.",
        "tools.rdp": "Escritorio remoto", "tools.rdpDetail": "Abre Windows App de Microsoft, que pide la contraseña por sí misma.",
        "tools.nla": "Se requiere autenticación a nivel de red",

        "ping.title": "Ping a {device}", "ping.fromMac": "Desde este Mac", "ping.fromHub": "Desde el hub de Wantastic",
        "ping.packets": "Paquetes", "ping.start": "Iniciar", "ping.stop": "Detener", "ping.min": "Mín.", "ping.avg": "Media",
        "ping.max": "Máx.", "ping.loss": "Pérdida", "ping.jitter": "Fluctuación", "ping.copy": "Copiar resultados",
        "ping.noReply": "Sin respuesta", "ping.path": "Ruta: {path}",
        "ping.footerMac": "Los paquetes salen de este Mac por su túnel de Wantastic.",
        "ping.footerHub": "El hub de Wantastic envía los paquetes, así que funciona con dispositivos fuera del túnel de este Mac.",
        "ping.failed": "El ping falló: {error}", "ping.rtt": "Ida y vuelta", "ping.seq": "Respuesta",

        "trace.title": "Traceroute a {device}", "trace.overlay": "A través de Wantastic",
        "trace.overlayFooter": "WireGuard oculta los saltos dentro del túnel: espera 1 o 2 saltos. Esto muestra si la ruta del túnel funciona.",
        "trace.underlay": "Ruta de Internet al dispositivo",
        "trace.underlayFooter": "La ruta real a la dirección pública del dispositivo, útil para dudas sobre conexión directa (P2P y NAT).",
        "trace.hop": "Salto", "trace.address": "Dirección", "trace.name": "Nombre", "trace.rtt": "Idas y vueltas",
        "trace.lookup": "Buscar", "trace.unavailable": "Traceroute no está disponible en este Mac (error {error}).",
        "trace.unsupported": "Traceroute solo admite direcciones IPv4.",
        "trace.noEndpoint": "No se conoce ninguna dirección pública de este dispositivo.", "trace.done": "Terminado",

        "winbox.missing": "WinBox no está instalado", "winbox.get": "Obtener WinBox", "winbox.copy": "Copiar dirección",
        "winbox.missingBody": "Instala MikroTik WinBox para macOS y vuelve a intentarlo. O copia la dirección en WinBox.",
        "rdp.missing": "Escritorio remoto necesita Windows App de Microsoft", "rdp.get": "Obtener Windows App",
        "rdp.missingBody": "Instala la app gratuita Windows App desde el App Store y vuelve a intentarlo.",
        "rdp.failed": "No se pudo preparar el archivo de Escritorio remoto: {error}",
        "launch.failed": "No se pudo abrir {target}.",

        "term.title": "Nueva sesión SSH", "term.user": "Nombre de usuario", "term.port": "Puerto", "term.auth": "Iniciar sesión con",
        "term.password": "Contraseña", "term.key": "Clave", "term.savePassword": "Guardar la contraseña en el llavero",
        "term.connect": "Conectar", "term.connecting": "Conectando con {target}…", "term.connected": "Conectado",
        "term.closed": "Conexión cerrada", "term.reconnect": "Volver a conectar",
        "term.authFailed": "No se aceptó el nombre de usuario, la contraseña o la clave.",
        "term.hostKeyTitle": "¿Confiar en este dispositivo?",
        "term.hostKeyBody": "Es la primera conexión con {target}. Comprueba que esta huella coincide con la clave SSH del dispositivo:",
        "term.trust": "Confiar y conectar", "term.hostKeyChanged": "La identidad del dispositivo cambió",
        "term.hostKeyChangedBody": "La clave SSH de {target} no es la que se guardó antes. Alguien podría estar interceptando la conexión, o el dispositivo se reinstaló.",
        "term.savedKey": "Guardada", "term.newKey": "Actual", "term.removeKey": "Eliminar la clave guardada",
        "term.removeKeyConfirm": "¿Eliminar la clave guardada de {target}? La próxima conexión te pedirá que vuelvas a confiar en el dispositivo.",
        "term.unsupported": "El servidor SSH de este dispositivo usa un cifrado antiguo que la terminal integrada no admite.",
        "term.copyCommand": "Copiar comando ssh", "term.unreachable": "No se pudo llegar a {target}: {error}",
        "term.vpnDown": "La VPN se desconectó.", "term.closeTitle": "¿Cerrar esta sesión?",
        "term.closeBody": "La conexión SSH con {target} terminará.", "term.closeConfirm": "Cerrar",
        "term.generateKey": "Generar clave", "term.copyPublicKey": "Copiar clave pública", "term.importKey": "Importar clave…",
        "term.saveFailed": "No se pudo guardar la contraseña en el llavero, así que se te pedirá de nuevo la próxima vez. Ayuda: https://wantastic.app/docs",
        "term.keyNone": "Aún no hay clave", "term.keyRSA": "La terminal integrada no admite claves RSA. Usa una clave Ed25519.",
        "term.keyEncrypted": "Aún no se admiten claves protegidas con frase de contraseña. Importa una clave Ed25519 sin cifrar.",
        "term.keyInvalid": "Este archivo no es una clave privada OpenSSH Ed25519.",
        "term.keyFooter": "Añade la clave pública a ~/.ssh/authorized_keys en el dispositivo.",
        "term.pasteTitle": "¿Pegar {count} líneas?", "term.paste": "Pegar", "term.newSession": "Nueva sesión SSH…",
        "term.device": "Dispositivo", "term.status": "{state} · {address} · {fingerprint}",
        "term.disconnected": "Desconectado", "term.copy": "Copiar", "term.selectAll": "Seleccionar todo",
        "term.clear": "Borrar el historial", "term.passwordPrompt": "Contraseña de {target}",

        // iOS (DeviceStrings(device:)): "ios." keys replace the Mac wording;
        // {here} is "iPhone" or "iPad".
        "ios.tools.unknown": "Este dispositivo no informa su acceso remoto. Compruébalo desde este {here} para encontrar SSH, Compartir pantalla y Escritorio remoto.",
        "ios.tools.otherAccount": "Este dispositivo está en otra cuenta distinta de la VPN de este {here} ({account}). Cambia de cuenta para llegar a él.",
        "ios.tools.mayBlock": "No se puede llegar desde este {here}. Las reglas de acceso o un cortafuegos pueden bloquearlo.",
        "ios.tools.direct": "Desde este {here}",
        "ios.tools.pingDetail": "Idas y vueltas desde este {here} o desde el hub de Wantastic",
        "ios.tools.traceDetail": "La ruta desde este {here} hasta el dispositivo",
        "ios.tools.webDetail": "Abre {url} en Wantastic",
        "ios.tools.vncDetail": "Abre tu app de VNC, que pide la contraseña por sí misma.",
        "ios.tools.winboxDetail": "Abre la página Winbox de este dispositivo en la consola web",
        "ios.ping.fromMac": "Desde este {here}",
        "ios.ping.footerMac": "Los paquetes salen de este {here} por su túnel de Wantastic.",
        "ios.ping.footerHub": "El hub de Wantastic envía los paquetes, así que funciona con dispositivos fuera del túnel de este {here}.",
        "ios.trace.unavailable": "Traceroute no está disponible en este {here} (error {error}).",
        "section.device": "Dispositivo",
        "section.network": "Red",
        "section.remote": "Acceso remoto",
        "common.copyAddress": "Copiar dirección",
        "common.refresh": "Actualizar",
        "vnc.noApp": "No hay ninguna app para compartir pantalla en este {here}",
        "vnc.noAppBody": "El {here} no incluye Compartir pantalla. Instala una app de VNC o copia la dirección en ella.",
        "rdp.getBody": "Escritorio remoto en el {here} necesita la Windows App gratuita de Microsoft.",
        "term.keys": "Teclas",
        "term.backgroundEnded": "La sesión terminó mientras Wantastic estaba en segundo plano.",
        "term.bigger": "Texto más grande",
        "term.smaller": "Texto más pequeño",
        "term.defaultSize": "Tamaño predeterminado",
        "term.oneSession": "Cierra primero la sesión abierta con {target}.",
        "key.esc": "Escape",
        "key.ctrl": "Control",
        "key.tab": "Tabulador",
        "key.up": "Flecha arriba",
        "key.down": "Flecha abajo",
        "key.left": "Flecha izquierda",
        "key.right": "Flecha derecha",
        "key.pipe": "Barra vertical",
        "key.tilde": "Tilde",
        "key.slash": "Barra",
        "key.dash": "Guion",
        "key.paste": "Pegar",
    ],
    "de": [
        "tab.overview": "Übersicht", "tab.interfaces": "Schnittstellen", "tab.wifi": "WLAN", "tab.cellular": "Mobilfunk",
        "tab.lan": "LAN", "tab.users": "Benutzer", "tab.firewall": "Firewall", "tab.routes": "Routen",
        "tab.dns": "DNS und DHCP", "tab.information": "Informationen", "tab.tools": "Werkzeuge", "tab.more": "Mehr",

        "header.online": "Online", "header.offline": "Offline",
        "header.shared": "Geteilt von {owner} · Nur Ansicht",
        "header.lastReported": "Zuletzt gemeldet {age}", "header.neverReported": "Dieses Gerät hat seine Daten noch nicht gemeldet.",
        "header.neverReportedRouterOS": "Dieses Gerät hat seine Daten noch nicht gemeldet. Stattdessen siehst du, was RouterOS meldet.",
        "header.stale": "Die Daten dieses Geräts sind veraltet. Zuletzt gemeldet {age}.",
        "header.refresh": "Aktualisieren", "header.refreshing": "Gerät wird abgefragt …",

        "action.ssh": "SSH", "action.vnc": "Bildschirmfreigabe", "action.rdp": "Remotedesktop", "action.web": "Webseite",
        "action.winbox": "Winbox", "action.ping": "Ping", "action.trace": "Traceroute",
        "action.sshTo": "SSH zu {device}", "action.vncTo": "Bildschirmfreigabe mit {device}",
        "action.rdpTo": "Remotedesktop zu {device}",
        "action.newWindow": "In neuem Fenster öffnen", "action.tools": "Werkzeuge",

        "state.loadFailed": "Die Daten dieses Geräts konnten nicht geladen werden", "state.tryAgain": "Erneut versuchen",
        "state.noData": "Dieses Gerät meldet diese Informationen nicht.", "state.loading": "Wird geladen …",
        "state.timeout": "Die Wantastic-Konsole hat nicht rechtzeitig geantwortet.",
        "state.offline": "Keine Verbindung zur Wantastic-Konsole.",

        "common.copy": "Kopieren", "common.copied": "Kopiert", "common.close": "Schließen", "common.cancel": "Abbrechen",
        "common.done": "Fertig", "common.getHelp": "Hilfe erhalten", "common.on": "Ein", "common.off": "Aus",
        "common.yes": "Ja", "common.no": "Nein", "common.unknown": "Unbekannt", "common.auto": "Automatisch",
        "common.up": "Aktiv", "common.down": "Inaktiv", "common.open": "Offen",

        "ov.status": "Status", "ov.uptime": "Laufzeit", "ov.traffic": "Datenverkehr", "ov.lastSeen": "Zuletzt gesehen",
        "ov.cpu": "CPU", "ov.memory": "Arbeitsspeicher", "ov.storage": "Speicher", "ov.health": "Zustand",
        "ov.speedTest": "Täglicher Geschwindigkeitstest", "ov.download": "Download", "ov.upload": "Upload", "ov.latency": "Latenz",
        "ov.speedTestNote": "Vom Gerät einmal täglich gemessen. Das Öffnen dieser Seite startet nie einen Test.",
        "ov.identity": "Gerät", "ov.manufacturer": "Hersteller", "ov.model": "Modell", "ov.software": "Software",
        "ov.hardware": "Hardware", "ov.serial": "Seriennummer", "ov.hostname": "Hostname",
        "ov.addresses": "Adressen", "ov.vpnIP": "VPN-Adresse", "ov.publicIP": "Öffentliche Adresse",
        "ov.location": "Standort", "ov.openMap": "In Karten öffnen",

        "if.name": "Name", "if.status": "Status", "if.ipv4": "IPv4", "if.ipv6": "IPv6", "if.mac": "MAC",
        "if.speed": "Geschwindigkeit", "if.traffic": "Empfangen / gesendet", "if.rate": "Aktuell",

        "wifi.radios": "Funkmodule", "wifi.ssids": "Netzwerke", "wifi.stations": "Verbundene Geräte",
        "wifi.band": "Band", "wifi.channel": "Kanal", "wifi.width": "Breite", "wifi.power": "Sendeleistung",
        "wifi.noise": "Rauschen", "wifi.utilisation": "Kanalauslastung", "wifi.signal": "Signal", "wifi.rate": "Rate",
        "wifi.standard": "Standard", "wifi.hidden": "Versteckt", "wifi.noStations": "Keine Geräte verbunden.",
        "wifi.radio": "Funkmodul", "wifi.ssid": "Netzwerk", "wifi.snr": "SNR", "wifi.stationCount": "Geräte",

        "cell.technology": "Technologie", "cell.operator": "Netzbetreiber", "cell.band": "Band", "cell.cell": "Zelle",
        "cell.imei": "IMEI", "cell.apn": "APN", "cell.carriers": "Träger", "cell.temperature": "Temperatur",
        "cell.signal": "Signal", "cell.role": "Rolle", "cell.location": "GNSS-Position", "cell.modem": "Modem",

        "lan.title": "Geräte in seinen Netzwerken", "lan.address": "Adresse", "lan.mac": "MAC", "lan.vendor": "Hersteller",
        "lan.host": "Name", "lan.interface": "Schnittstelle", "lan.lastSeen": "Zuletzt gesehen", "lan.gateway": "Gateway",
        "lan.reachable": "Erreichbar",

        "users.accounts": "Konten", "users.sessions": "Sitzungen", "users.admin": "Administrator",
        "users.standard": "Standard", "users.disabled": "Deaktiviert", "users.loggedIn": "Angemeldet",
        "users.lastLogon": "Letzte Anmeldung", "users.client": "Von", "users.since": "Seit", "users.type": "Typ",
        "users.viewOnly": "Kontoaktionen gibt es in der Webkonsole.",

        "fw.firewall": "Firewall", "fw.type": "Typ", "fw.config": "Stufe", "fw.nat": "NAT",
        "fw.portMappings": "Portweiterleitungen",

        "rt.destination": "Ziel", "rt.gateway": "Gateway", "rt.interface": "Schnittstelle", "rt.metric": "Metrik",
        "rt.origin": "Herkunft",

        "dns.servers": "DNS-Server", "dns.leases": "DHCP-Leases", "dns.address": "Adresse", "dns.mac": "MAC",
        "dns.host": "Name",

        "tools.remoteAccess": "Fernzugriff", "tools.reported": "Vom Gerät gemeldet",
        "tools.checked": "Geprüft {age}", "tools.checkAgain": "Erneut prüfen", "tools.checking": "Wird geprüft …",
        "tools.check": "Prüfen", "tools.open": "Offen", "tools.noAnswer": "Keine Antwort",
        "tools.noAnswerKind": "{service}: keine Antwort. Zugriffsregeln, eine Firewall oder eine Zeitüberschreitung können die Ursache sein.",
        "tools.off": "{service} ist auf diesem Gerät ausgeschaltet.",
        "tools.loopback": "{service} lauscht nur auf dem Gerät selbst.",
        "tools.notListening": "{service} ist eingeschaltet, aber nichts lauscht.",
        "tools.unknown": "Dieses Gerät meldet seinen Fernzugriff nicht. Prüfe es von diesem Mac aus, um SSH, Bildschirmfreigabe und Remotedesktop zu finden.",
        "tools.connectFirst": "Verbinde dich, um den Fernzugriff zu nutzen.",
        "tools.otherAccount": "Dieses Gerät gehört zu einem anderen Konto als das VPN dieses Macs ({account}). Wechsle das Konto, um es zu erreichen.",
        "tools.accountUnverified": "Es ließ sich nicht bestätigen, dass dieses Gerät im selben Konto ist wie das VPN dieses Macs. Du kannst es trotzdem versuchen; liegt es in einem anderen Konto, antwortet es nicht.",
        "ios.tools.accountUnverified": "Es ließ sich nicht bestätigen, dass dieses Gerät im selben Konto ist wie das VPN dieses {here}. Du kannst es trotzdem versuchen; liegt es in einem anderen Konto, antwortet es nicht.",
        "tools.offline": "{device} ist offline.", "tools.noAddress": "Dieses Gerät hat noch keine VPN-Adresse.",
        "tools.mayBlock": "Von diesem Mac aus nicht erreichbar. Zugriffsregeln oder eine Firewall blockieren es möglicherweise.",
        "tools.connect": "Verbinden", "tools.direct": "Von diesem Mac",
        "tools.ping": "Ping", "tools.pingDetail": "Paketlaufzeiten von diesem Mac oder vom Wantastic-Hub",
        "tools.trace": "Traceroute", "tools.traceDetail": "Der Weg von diesem Mac zum Gerät",
        "tools.ssh": "SSH-Terminal", "tools.sshDetail": "Das integrierte Terminal, direkt zum Gerät",
        "tools.web": "Webseite", "tools.webDetail": "Öffnet {url} in deinem Browser",
        "tools.webNone": "Für dieses Gerät ist keine Webseite bekannt.",
        "tools.webConsole": "In der Webkonsole öffnen", "tools.webConsoleDetail": "Der Konsolenbrowser funktioniert von überall",
        "tools.winbox": "Winbox", "tools.winboxDetail": "Öffnet MikroTik WinBox auf {address}",
        "tools.vnc": "Bildschirmfreigabe", "tools.vncDetail": "Öffnet die Bildschirmfreigabe, die selbst nach dem Passwort fragt.",
        "tools.rdp": "Remotedesktop", "tools.rdpDetail": "Öffnet Microsofts Windows App, die selbst nach dem Passwort fragt.",
        "tools.nla": "Authentifizierung auf Netzwerkebene erforderlich",

        "ping.title": "Ping an {device}", "ping.fromMac": "Von diesem Mac", "ping.fromHub": "Vom Wantastic-Hub",
        "ping.packets": "Pakete", "ping.start": "Starten", "ping.stop": "Stoppen", "ping.min": "Min.", "ping.avg": "Mittel",
        "ping.max": "Max.", "ping.loss": "Verlust", "ping.jitter": "Jitter", "ping.copy": "Ergebnisse kopieren",
        "ping.noReply": "Keine Antwort", "ping.path": "Weg: {path}",
        "ping.footerMac": "Die Pakete verlassen diesen Mac über seinen Wantastic-Tunnel.",
        "ping.footerHub": "Der Wantastic-Hub sendet die Pakete, daher funktioniert das auch für Geräte außerhalb des Tunnels dieses Macs.",
        "ping.failed": "Ping fehlgeschlagen: {error}", "ping.rtt": "Laufzeit", "ping.seq": "Antwort",

        "trace.title": "Traceroute zu {device}", "trace.overlay": "Über Wantastic",
        "trace.overlayFooter": "WireGuard verbirgt die Hops im Tunnel, rechne also mit 1 oder 2 Hops. Das zeigt, ob der Tunnelweg funktioniert.",
        "trace.underlay": "Internetweg zum Gerät",
        "trace.underlayFooter": "Der tatsächliche Weg zur öffentlichen Adresse des Geräts, nützlich bei Fragen zur Direktverbindung (P2P und NAT).",
        "trace.hop": "Hop", "trace.address": "Adresse", "trace.name": "Name", "trace.rtt": "Laufzeiten",
        "trace.lookup": "Nachschlagen", "trace.unavailable": "Traceroute ist auf diesem Mac nicht verfügbar (Fehler {error}).",
        "trace.unsupported": "Traceroute unterstützt nur IPv4-Adressen.",
        "trace.noEndpoint": "Für dieses Gerät ist keine öffentliche Adresse bekannt.", "trace.done": "Fertig",

        "winbox.missing": "WinBox ist nicht installiert", "winbox.get": "WinBox laden", "winbox.copy": "Adresse kopieren",
        "winbox.missingBody": "Installiere MikroTik WinBox für macOS und versuche es erneut. Oder kopiere die Adresse in WinBox.",
        "rdp.missing": "Remotedesktop braucht Microsofts Windows App", "rdp.get": "Windows App laden",
        "rdp.missingBody": "Installiere die kostenlose Windows App aus dem App Store und versuche es erneut.",
        "rdp.failed": "Die Remotedesktop-Datei konnte nicht vorbereitet werden: {error}",
        "launch.failed": "{target} konnte nicht geöffnet werden.",

        "term.title": "Neue SSH-Sitzung", "term.user": "Benutzername", "term.port": "Port", "term.auth": "Anmelden mit",
        "term.password": "Passwort", "term.key": "Schlüssel", "term.savePassword": "Passwort im Schlüsselbund sichern",
        "term.connect": "Verbinden", "term.connecting": "Verbindung zu {target} wird hergestellt …", "term.connected": "Verbunden",
        "term.closed": "Verbindung beendet", "term.reconnect": "Erneut verbinden",
        "term.authFailed": "Benutzername, Passwort oder Schlüssel wurde nicht akzeptiert.",
        "term.hostKeyTitle": "Diesem Gerät vertrauen?",
        "term.hostKeyBody": "Dies ist die erste Verbindung zu {target}. Prüfe, ob dieser Fingerabdruck zum SSH-Schlüssel des Geräts passt:",
        "term.trust": "Vertrauen und verbinden", "term.hostKeyChanged": "Die Identität des Geräts hat sich geändert",
        "term.hostKeyChangedBody": "Der SSH-Schlüssel von {target} ist nicht der zuvor gespeicherte. Möglicherweise fängt jemand die Verbindung ab, oder das Gerät wurde neu installiert.",
        "term.savedKey": "Gespeichert", "term.newKey": "Aktuell", "term.removeKey": "Gespeicherten Schlüssel entfernen",
        "term.removeKeyConfirm": "Gespeicherten Schlüssel von {target} entfernen? Bei der nächsten Verbindung musst du dem Gerät erneut vertrauen.",
        "term.unsupported": "Der SSH-Server dieses Geräts nutzt ältere Verschlüsselung, die das integrierte Terminal nicht unterstützt.",
        "term.copyCommand": "ssh-Befehl kopieren", "term.unreachable": "{target} ist nicht erreichbar: {error}",
        "term.vpnDown": "Das VPN wurde getrennt.", "term.closeTitle": "Diese Sitzung schließen?",
        "term.closeBody": "Die SSH-Verbindung zu {target} wird beendet.", "term.closeConfirm": "Schließen",
        "term.generateKey": "Schlüssel erzeugen", "term.copyPublicKey": "Öffentlichen Schlüssel kopieren", "term.importKey": "Schlüssel importieren …",
        "term.saveFailed": "Das Passwort konnte nicht im Schlüsselbund gesichert werden; du wirst beim nächsten Mal erneut gefragt. Hilfe: https://wantastic.app/docs",
        "term.keyNone": "Noch kein Schlüssel", "term.keyRSA": "RSA-Schlüssel werden vom integrierten Terminal nicht unterstützt. Verwende einen Ed25519-Schlüssel.",
        "term.keyEncrypted": "Schlüssel mit Passphrase werden noch nicht unterstützt. Importiere einen unverschlüsselten Ed25519-Schlüssel.",
        "term.keyInvalid": "Diese Datei ist kein privater OpenSSH-Ed25519-Schlüssel.",
        "term.keyFooter": "Füge den öffentlichen Schlüssel auf dem Gerät zu ~/.ssh/authorized_keys hinzu.",
        "term.pasteTitle": "{count} Zeilen einfügen?", "term.paste": "Einfügen", "term.newSession": "Neue SSH-Sitzung …",
        "term.device": "Gerät", "term.status": "{state} · {address} · {fingerprint}",
        "term.disconnected": "Getrennt", "term.copy": "Kopieren", "term.selectAll": "Alles auswählen",
        "term.clear": "Verlauf löschen", "term.passwordPrompt": "Passwort für {target}",

        // iOS (DeviceStrings(device:)): "ios." keys replace the Mac wording;
        // {here} is "iPhone" or "iPad".
        "ios.tools.unknown": "Dieses Gerät meldet seinen Fernzugriff nicht. Prüfe es von diesem {here} aus, um SSH, Bildschirmfreigabe und Remotedesktop zu finden.",
        "ios.tools.otherAccount": "Dieses Gerät gehört zu einem anderen Konto als das VPN dieses {here} ({account}). Wechsle das Konto, um es zu erreichen.",
        "ios.tools.mayBlock": "Von diesem {here} aus nicht erreichbar. Zugriffsregeln oder eine Firewall blockieren es möglicherweise.",
        "ios.tools.direct": "Von diesem {here}",
        "ios.tools.pingDetail": "Paketlaufzeiten von diesem {here} oder vom Wantastic-Hub",
        "ios.tools.traceDetail": "Der Weg von diesem {here} zum Gerät",
        "ios.tools.webDetail": "Öffnet {url} in Wantastic",
        "ios.tools.vncDetail": "Öffnet deine VNC-App, die selbst nach dem Passwort fragt.",
        "ios.tools.winboxDetail": "Öffnet die Winbox-Seite dieses Geräts in der Webkonsole",
        "ios.ping.fromMac": "Von diesem {here}",
        "ios.ping.footerMac": "Die Pakete verlassen dieses {here} über seinen Wantastic-Tunnel.",
        "ios.ping.footerHub": "Der Wantastic-Hub sendet die Pakete, daher funktioniert das auch für Geräte außerhalb des Tunnels dieses {here}.",
        "ios.trace.unavailable": "Traceroute ist auf diesem {here} nicht verfügbar (Fehler {error}).",
        "section.device": "Gerät",
        "section.network": "Netzwerk",
        "section.remote": "Fernzugriff",
        "common.copyAddress": "Adresse kopieren",
        "common.refresh": "Aktualisieren",
        "vnc.noApp": "Keine App für Bildschirmfreigabe auf diesem {here}",
        "vnc.noAppBody": "Das {here} hat keine eingebaute Bildschirmfreigabe. Installiere eine VNC-App oder kopiere die Adresse hinein.",
        "rdp.getBody": "Remotedesktop auf dem {here} braucht die kostenlose Windows App von Microsoft.",
        "term.keys": "Tasten",
        "term.backgroundEnded": "Die Sitzung wurde beendet, während Wantastic im Hintergrund war.",
        "term.bigger": "Größerer Text",
        "term.smaller": "Kleinerer Text",
        "term.defaultSize": "Standardgröße",
        "term.oneSession": "Beende zuerst die offene Sitzung zu {target}.",
        "key.esc": "Escape",
        "key.ctrl": "Control",
        "key.tab": "Tabulator",
        "key.up": "Pfeil nach oben",
        "key.down": "Pfeil nach unten",
        "key.left": "Pfeil nach links",
        "key.right": "Pfeil nach rechts",
        "key.pipe": "Senkrechter Strich",
        "key.tilde": "Tilde",
        "key.slash": "Schrägstrich",
        "key.dash": "Bindestrich",
        "key.paste": "Einsetzen",
    ],
]
