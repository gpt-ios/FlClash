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
  private let stateLock = NSLock()
  private var storedManager: NETunnelProviderManager?
  private var preparationTask: Task<NETunnelProviderManager, Error>?
  private var preparationGeneration: UInt64 = 0

  private var manager: NETunnelProviderManager? {
    stateLock.lock()
    defer { stateLock.unlock() }
    return storedManager
  }

  private func sharedPreparationTask()
    -> (task: Task<NETunnelProviderManager, Error>, generation: UInt64) {
    stateLock.lock()
    defer { stateLock.unlock() }
    if let storedManager {
      return (Task<NETunnelProviderManager, Error> { storedManager }, preparationGeneration)
    }
    if let preparationTask {
      return (preparationTask, preparationGeneration)
    }

    preparationGeneration &+= 1
    let generation = preparationGeneration
    let providerBundleIdentifier = self.providerBundleIdentifier
    let appGroupIdentifier = self.appGroupIdentifier
    let localizedDescription = self.localizedDescription
    let task = Task<NETunnelProviderManager, Error> {
      let managers = try await NETunnelProviderManager.loadAllFromPreferences()
      let selected = managers.first(where: { candidate in
        guard let proto = candidate.protocolConfiguration as? NETunnelProviderProtocol else {
          return false
        }
        return proto.providerBundleIdentifier == providerBundleIdentifier
      }) ?? NETunnelProviderManager()

      let existingProto = selected.protocolConfiguration as? NETunnelProviderProtocol
      let configurationMatches = existingProto?.providerBundleIdentifier == providerBundleIdentifier &&
        existingProto?.serverAddress == "FlClash" &&
        (existingProto?.providerConfiguration?["appGroupIdentifier"] as? String) == appGroupIdentifier
      let metadataMatches = selected.localizedDescription == localizedDescription && selected.isEnabled
      if !configurationMatches || !metadataMatches {
        let proto = existingProto ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerBundleIdentifier
        proto.serverAddress = "FlClash"
        proto.providerConfiguration = ["appGroupIdentifier": appGroupIdentifier]
        selected.protocolConfiguration = proto
        selected.localizedDescription = localizedDescription
        selected.isEnabled = true
        try await selected.saveToPreferences()
      }
      // Always reload after the optional save so the cached object reflects
      // the preferences daemon's latest persisted representation.
      try await selected.loadFromPreferences()
      return selected
    }
    preparationTask = task
    return (task, generation)
  }

  private func storePreparedManager(
    _ prepared: NETunnelProviderManager,
    generation: UInt64
  ) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    // An older failed preparation must not publish or clear a newer attempt.
    guard generation == preparationGeneration else { return false }
    if storedManager == nil {
      storedManager = prepared
    }
    preparationTask = nil
    return true
  }

  /// Drops cached NetworkExtension objects after the system reports that
  /// VPN preferences changed (including removal or reset outside this app).
  /// In-flight preparation results are prevented from repopulating the cache.
  func invalidatePreferencesCache() {
    stateLock.lock()
    defer { stateLock.unlock() }
    preparationGeneration &+= 1
    storedManager = nil
    preparationTask = nil
  }

  private func clearPreparationTask(generation: UInt64) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard generation == preparationGeneration else { return false }
    preparationTask = nil
    return true
  }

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
    // All concurrent callers await the same preference-load/save task.
    // If a configuration-change notification invalidates that task while it
    // is suspended, discard its result and retry against fresh preferences.
    while true {
      if manager != nil { return }
      let preparation = sharedPreparationTask()
      do {
        let prepared = try await preparation.task.value
        if storePreparedManager(prepared, generation: preparation.generation) {
          return
        }
      } catch {
        if clearPreparationTask(generation: preparation.generation) {
          throw error
        }
      }
    }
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
