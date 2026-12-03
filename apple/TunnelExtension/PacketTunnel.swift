import WantasticTunnel

/// The extension's principal class (Info.plist NSExtensionPrincipalClass).
/// All the work is in WantasticTunnel.PacketTunnelProvider; this subclass
/// only gives the system a class in the extension's own module to create.
final class PacketTunnel: PacketTunnelProvider, @unchecked Sendable {}
