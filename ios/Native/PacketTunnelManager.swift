import Foundation
import NetworkExtension

/// Owns the containing app's NetworkExtension preferences and requests the
/// Packet Tunnel extension to start or stop. The extension bundle identifier
/// and App Group are supplied by the signed Xcode build configuration.
@available(iOS 15.0, *)
final class PacketTunnelManager {
  enum TunnelError: LocalizedError {
    case invalidConfiguration
    case managerUnavailable

    var errorDescription: String? {
      switch self {
      case .invalidConfiguration:
        return "Packet Tunnel extension bundle identifier is not configured."
      case .managerUnavailable:
        return "Packet Tunnel VPN configuration is unavailable."
      }
    }
  }

  private let providerBundleIdentifier: String
  private let appGroupIdentifier: String
  private let localizedDescription: String
  private var manager: NETunnelProviderManager?

  init(
    providerBundleIdentifier: String,
    appGroupIdentifier: String,
    localizedDescription: String = "FlClash"
  ) {
    self.providerBundleIdentifier = providerBundleIdentifier
    self.appGroupIdentifier = appGroupIdentifier
    self.localizedDescription = localizedDescription
  }

  func prepare() async throws {
    guard !providerBundleIdentifier.isEmpty, !appGroupIdentifier.isEmpty else {
      throw TunnelError.invalidConfiguration
    }
    // Keep one manager/connection instance for the lifetime of this plugin.
    // Re-loading preferences on every start replaced the connection object and
    // could leave IOSServicePlugin observing status changes on an obsolete one.
    if manager != nil { return }
    let managers = try await NETunnelProviderManager.loadAllFromPreferences()
    let selected = managers.first(where: { candidate in
      guard let proto = candidate.protocolConfiguration as? NETunnelProviderProtocol else {
        return false
      }
      return proto.providerBundleIdentifier == providerBundleIdentifier
    }) ?? NETunnelProviderManager()

    let proto = NETunnelProviderProtocol()
    proto.providerBundleIdentifier = providerBundleIdentifier
    proto.serverAddress = "FlClash"
    proto.providerConfiguration = ["appGroupIdentifier": appGroupIdentifier]
    selected.protocolConfiguration = proto
    selected.localizedDescription = localizedDescription
    selected.isEnabled = true
    try await selected.saveToPreferences()
    try await selected.loadFromPreferences()
    manager = selected
  }

  /// Starts synchronously after preferences have been prepared. Keeping the
  /// final NetworkExtension call synchronous lets the Runner serialize it with
  /// newer start/stop intents on the main queue.
  func startPrepared(revision: Int) throws {
    guard let manager else { throw TunnelError.managerUnavailable }
    try manager.connection.startVPNTunnel(options: ["revision": NSNumber(value: revision)])
  }

  func stop() {
    manager?.connection.stopVPNTunnel()
  }

  /// Forwards the existing Flutter Core channel payload to the one Core
  /// instance running inside the Packet Tunnel process.
  func sendProviderMessage(_ data: Data) async throws -> Data? {
    guard
      let session = manager?.connection as? NETunnelProviderSession,
      manager?.connection.status == .connected
    else {
      throw TunnelError.managerUnavailable
    }
    return try await withCheckedThrowingContinuation { continuation in
      do {
        try session.sendProviderMessage(data) { response in
          continuation.resume(returning: response)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  /// Unix epoch milliseconds, matching the Dart Service.getRunTime contract.
  var runTimeMilliseconds: Int64 {
    guard
      let date = manager?.connection.connectedDate,
      manager?.connection.status == .connected
    else { return 0 }
    return Int64(date.timeIntervalSince1970 * 1000)
  }

  var status: NEVPNStatus {
    manager?.connection.status ?? .invalid
  }

  var vpnConnection: NEVPNConnection? {
    manager?.connection
  }
}
