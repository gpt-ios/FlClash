import Foundation
import NetworkExtension
import Darwin

/// iOS has no Android per-app UID/package lookup or VpnService protect call.
/// The callbacks therefore report no process owner and treat protection as a
/// successful no-op, matching the iOS platform boundary.
protocol PacketTunnelTunCallbacks: AnyObject {
  func protect(_ fileDescriptor: Int32) -> Bool
  func resolveUid(protocol protocolNumber: Int32, source: String, target: String) -> Int32
  func resolvePackage(uid: Int32) -> String
}

final class IOSPacketTunnelTunCallbacks: PacketTunnelTunCallbacks {
  func protect(_ fileDescriptor: Int32) -> Bool { true }
  func resolveUid(protocol protocolNumber: Int32, source: String, target: String) -> Int32 { -1 }
  func resolvePackage(uid: Int32) -> String { "" }
}

/// The narrow Go mobile API surface used by the Packet Tunnel.
///
/// A concrete adapter is supplied by the generated gomobile framework. Keeping
/// the boundary explicit prevents this provider from depending on guessed
/// generated Objective-C symbol names.
protocol PacketTunnelCoreRuntime: AnyObject {
  func quickSetup(
    initParameters: String,
    setupParameters: String,
    completion: @escaping (String?) -> Void
  )

  func startTun(
    fileDescriptor: Int32,
    callbacks: PacketTunnelTunCallbacks,
    stack: String,
    address: String,
    dns: String,
    options: String
  ) -> Bool

  func invokeMethod(
    request: String,
    completion: @escaping (Data?) -> Void
  )

  func setEventListener(_ listener: ((Data) -> Void)?)

  func stopTun()
}

/// The extension target registers its gomobile-backed implementation before
/// NetworkExtension starts the provider. No fake Core implementation is used.
enum PacketTunnelCoreRuntimeRegistry {
  static var factory: (() throws -> PacketTunnelCoreRuntime)?
}

final class PacketTunnelProvider: NEPacketTunnelProvider {
  private enum ProviderError: LocalizedError {
    case missingAppGroupIdentifier
    case missingSharedState
    case coreAdapterUnavailable
    case coreSetupFailed(String)
    case coreTunStartFailed

    var errorDescription: String? {
      switch self {
      case .missingAppGroupIdentifier:
        return "Packet Tunnel provider configuration has no App Group identifier."
      case .missingSharedState:
        return "FlClash shared state was not found in the App Group container."
      case .coreAdapterUnavailable:
        return "The generated FlClashCore gomobile adapter has not been registered."
      case .coreSetupFailed(let message):
        return "FlClash Core setup failed: \(message)"
      case .coreTunStartFailed:
        return "FlClash Core could not attach to the NetworkExtension utun descriptor."
      }
    }
  }

  private let startupLock = NSLock()
  /// Go's mobile API wraps one process-global Core, so QuickSetup operations
  /// from different Swift runtime wrappers must never overlap.
  private let coreLifecycleQueue = DispatchQueue(label: "com.follow.clash.packet-tunnel.core-lifecycle")
  private var startupGeneration: UInt64 = 0
  private var pendingStartCompletion: ((Error?) -> Void)?
  private var core: PacketTunnelCoreRuntime?
  private let networkConfiguration = PacketTunnelNetworkConfiguration()

  private var startupCancelledError: Error {
    NSError(
      domain: "com.follow.clash.PacketTunnelProvider",
      code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Packet Tunnel startup was cancelled."]
    )
  }

  private func beginStartup(completion: @escaping (Error?) -> Void) -> UInt64 {
    startupLock.lock()
    startupGeneration &+= 1
    let previousCompletion = pendingStartCompletion
    let previousRuntime = core
    core = nil
    pendingStartCompletion = completion
    let generation = startupGeneration
    startupLock.unlock()

    // A repeated start can supersede an attempt after its runtime and event
    // listener were installed but before QuickSetup/StartTun finished. Take
    // and stop that runtime here so it cannot be orphaned when installCore
    // publishes the replacement instance.
    previousCompletion?(startupCancelledError)
    previousRuntime?.setEventListener(nil)
    previousRuntime?.stopTun()
    return generation
  }

  private func isCurrentStartup(_ generation: UInt64) -> Bool {
    startupLock.lock()
    defer { startupLock.unlock() }
    return startupGeneration == generation && pendingStartCompletion != nil
  }

  private func installCore(_ runtime: PacketTunnelCoreRuntime, generation: UInt64) -> Bool {
    startupLock.lock()
    defer { startupLock.unlock() }
    guard startupGeneration == generation, pendingStartCompletion != nil else { return false }
    core = runtime
    return true
  }

  private func installEventListenerIfCurrent(
    on runtime: PacketTunnelCoreRuntime,
    generation: UInt64,
    listener: @escaping (Data) -> Void
  ) -> Bool {
    startupLock.lock()
    defer { startupLock.unlock() }
    guard startupGeneration == generation,
          pendingStartCompletion != nil,
          let activeCore = core,
          activeCore === runtime else { return false }
    // Serialize listener installation with stopTunnel's generation invalidation.
    runtime.setEventListener(listener)
    return true
  }

  private func applyNetworkSettingsIfCurrent(
    _ settings: NEPacketTunnelNetworkSettings?,
    generation: UInt64,
    completion: @escaping (Error?) -> Void
  ) -> Bool {
    startupLock.lock()
    guard startupGeneration == generation, pendingStartCompletion != nil else {
      startupLock.unlock()
      return false
    }
    setTunnelNetworkSettings(settings) { error in
      // Never call back into startupLock from inside its critical section.
      DispatchQueue.global(qos: .userInitiated).async {
        completion(error)
      }
    }
    startupLock.unlock()
    return true
  }

  private func finishStartup(generation: UInt64, error: Error?) {
    startupLock.lock()
    guard startupGeneration == generation, let completion = pendingStartCompletion else {
      startupLock.unlock()
      return
    }
    pendingStartCompletion = nil
    startupLock.unlock()
    completion(error)
  }

  private func startCoreTunIfCurrent(
    _ runtime: PacketTunnelCoreRuntime,
    generation: UInt64,
    fileDescriptor: Int32,
    callbacks: PacketTunnelTunCallbacks,
    stack: String,
    address: String,
    dns: String,
    options: String
  ) -> Bool? {
    startupLock.lock()
    defer { startupLock.unlock() }
    guard startupGeneration == generation, pendingStartCompletion != nil else { return nil }
    // Serialize the synchronous Core attach against stopTunnel invalidation.
    return runtime.startTun(
      fileDescriptor: fileDescriptor,
      callbacks: callbacks,
      stack: stack,
      address: address,
      dns: dns,
      options: options
    )
  }

  private func cancelStartupAndTakeCore() -> (PacketTunnelCoreRuntime?, ((Error?) -> Void)?, UInt64) {
    startupLock.lock()
    startupGeneration &+= 1
    let generation = startupGeneration
    let completion = pendingStartCompletion
    pendingStartCompletion = nil
    let runtime = core
    core = nil
    startupLock.unlock()
    return (runtime, completion, generation)
  }

  private func clearNetworkSettingsIfCurrent(
    generation: UInt64,
    completion: @escaping () -> Void
  ) {
    startupLock.lock()
    guard startupGeneration == generation else {
      startupLock.unlock()
      completion()
      return
    }
    // Order the stop cleanup before any later start's settings request. If a
    // new generation already began, its settings must not be cleared here.
    setTunnelNetworkSettings(nil) { _ in
      DispatchQueue.global(qos: .utility).async {
        completion()
      }
    }
    startupLock.unlock()
  }

  override func startTunnel(
    options: [String: NSObject]?,
    completionHandler: @escaping (Error?) -> Void
  ) {
    let generation = beginStartup(completion: completionHandler)
    do {
      let appGroup = try appGroupIdentifier()
      let sharedStateURL = try sharedStateURL(appGroupIdentifier: appGroup)
      let sharedState = try Data(contentsOf: sharedStateURL)
      let configuration = try PacketTunnelConfiguration(sharedStateJSON: sharedState)

      _ = PacketTunnelCoreRuntimeRegistration.registered
      guard let factory = PacketTunnelCoreRuntimeRegistry.factory else {
        throw ProviderError.coreAdapterUnavailable
      }
      let runtime = try factory()
      guard installCore(runtime, generation: generation) else {
        runtime.stopTun()
        return
      }
      guard installEventListenerIfCurrent(
        on: runtime,
        generation: generation,
        listener: { [weak self] eventData in
          self?.sendCoreEventToContainingApp(eventData)
        }
      ) else {
        runtime.stopTun()
        return
      }

      _ = applyNetworkSettingsIfCurrent(
        networkConfiguration.makeSettings(for: configuration),
        generation: generation
      ) { [weak self] settingsError in
        guard let self, self.isCurrentStartup(generation) else { return }
        if let settingsError {
          self.failStartup(runtime: runtime, generation: generation, error: settingsError)
          return
        }

        self.startCore(
          runtime,
          generation: generation,
          appGroupIdentifier: appGroup,
          configuration: configuration
        )
      }
    } catch {
      // Even failures before Core creation must clear settings left by a
      // superseded/previous start, otherwise the device can remain routed
      // into a tunnel whose Core runtime is no longer alive.
      failStartup(runtime: nil, generation: generation, error: error)
    }
  }

  private func startCore(
    _ runtime: PacketTunnelCoreRuntime,
    generation: UInt64,
    appGroupIdentifier: String,
    configuration: PacketTunnelConfiguration
  ) {
    guard isCurrentStartup(generation) else { return }
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupIdentifier
    ) else {
      failStartup(
        runtime: runtime,
        generation: generation,
        error: ProviderError.missingAppGroupIdentifier
      )
      return
    }
    let initParameters: [String: Any] = [
      "home-dir": container.path,
      // Core uses SDK versions >= 29 to call TunHandler.ResolveUid instead of
      // its legacy procfs lookup. iOS has no Android SDK; this sentinel selects
      // the callback path, whose iOS implementation correctly returns -1.
      "version": 29
    ]
    guard
      let initData = try? JSONSerialization.data(withJSONObject: initParameters),
      let initJSON = String(data: initData, encoding: .utf8)
    else {
      failStartup(
        runtime: runtime,
        generation: generation,
        error: ProviderError.coreSetupFailed("Unable to encode Core init parameters.")
      )
      return
    }

    // QuickSetup mutates package-level Go state and has no cancellation handle.
    // Keep this lane occupied until its callback has completed and any stale
    // generation has performed its final StopTun. A later start must not begin
    // QuickSetup in the gap between an old setup callback and its cleanup.
    coreLifecycleQueue.async { [weak self, runtime] in
      guard let self else {
        runtime.setEventListener(nil)
        runtime.stopTun()
        return
      }
      // A start may have been stopped or superseded while waiting behind an
      // older QuickSetup. Do not let an obsolete queued task touch global Go state.
      guard self.isCurrentStartup(generation) else { return }

      let setupCompleted = DispatchSemaphore(value: 0)
      var setupMessage: String?
      runtime.quickSetup(
        initParameters: initJSON,
        setupParameters: configuration.setupParametersJSON
      ) { message in
        setupMessage = message
        setupCompleted.signal()
      }
      setupCompleted.wait()

      // Keep the runtime alive until QuickSetup replies. If stopTunnel wins
      // while Go is still setting up, stop it again before releasing the lane.
      guard self.isCurrentStartup(generation) else {
        runtime.setEventListener(nil)
        runtime.stopTun()
        return
      }
      if let message = setupMessage, !message.isEmpty {
        self.failStartup(
          runtime: runtime,
          generation: generation,
          error: ProviderError.coreSetupFailed(message)
        )
        return
      }

      do {
        guard self.isCurrentStartup(generation) else { return }
        let networkExtensionFD = try TunnelFileDescriptor.find()
        guard self.isCurrentStartup(generation) else { return }
        let coreFD = try TunnelFileDescriptor.duplicateForCore(networkExtensionFD)
        guard self.isCurrentStartup(generation) else {
          _ = close(coreFD)
          return
        }
        let options: [String: Any] = [
          "mtu": configuration.tunMTU,
          "congestion-controller": configuration.congestionController
        ]
        let optionsData = try JSONSerialization.data(withJSONObject: options)
        let optionsJSON = String(decoding: optionsData, as: UTF8.self)

        let started = self.startCoreTunIfCurrent(
          runtime,
          generation: generation,
          fileDescriptor: coreFD,
          callbacks: IOSPacketTunnelTunCallbacks(),
          stack: configuration.stack,
          address: self.networkConfiguration.tunAddress(for: configuration),
          dns: self.networkConfiguration.tunDNS(for: configuration),
          options: optionsJSON
        )
        guard let started else {
          _ = close(coreFD)
          return
        }
        guard started else {
          self.failStartup(
            runtime: runtime,
            generation: generation,
            error: ProviderError.coreTunStartFailed
          )
          return
        }
        self.finishStartup(generation: generation, error: nil)
      } catch {
        self.failStartup(runtime: runtime, generation: generation, error: error)
      }
    }
  }

  /// QuickSetup marks the Core as running before applying its config. If any
  /// later startup step fails, StopTun is required to stop listeners as well
  /// as release a partially-created TUN handler.
  private func failStartup(
    runtime: PacketTunnelCoreRuntime?,
    generation: UInt64,
    error: Error
  ) {
    guard isCurrentStartup(generation) else { return }
    runtime?.setEventListener(nil)
    runtime?.stopTun()
    startupLock.lock()
    guard startupGeneration == generation, pendingStartCompletion != nil else {
      startupLock.unlock()
      return
    }
    if let active = core, let runtime, active === runtime { core = nil }
    // Serialize the rollback request with a newer beginStartup. If the newer
    // generation already won, this stale failure must not clear its settings.
    setTunnelNetworkSettings(nil) { [weak self] _ in
      DispatchQueue.global(qos: .utility).async {
        self?.finishStartup(generation: generation, error: error)
      }
    }
    startupLock.unlock()
  }

  override func handleAppMessage(
    _ messageData: Data,
    completionHandler: ((Data?) -> Void)?
  ) {
    startupLock.lock()
    let runtime = core
    startupLock.unlock()
    guard let runtime else {
      completionHandler?(nil)
      return
    }
    guard let request = String(data: messageData, encoding: .utf8) else {
      completionHandler?(nil)
      return
    }
    runtime.invokeMethod(request: request) { response in
      completionHandler?(response)
    }
  }

  /// NetworkExtension does not provide unsolicited provider messages. Events
  /// are retained in the shared App Group queue for the Runner to drain when
  /// it next performs a provider-message round trip.
  private func sendCoreEventToContainingApp(_ eventData: Data) {
    guard let appGroup = try? appGroupIdentifier(),
          let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup
          ) else { return }
    let eventsURL = container.appendingPathComponent("core_events.jsonl", isDirectory: false)
    let descriptor = open(eventsURL.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { return }
    defer { _ = close(descriptor) }

    // O_APPEND makes each write append at the current end. Hold an advisory
    // lock as well so concurrent callbacks in this process cannot interleave
    // a JSON record if the kernel reports a partial write.
    guard flock(descriptor, LOCK_EX) == 0 else { return }
    defer { _ = flock(descriptor, LOCK_UN) }
    var originalFile = stat()
    guard fstat(descriptor, &originalFile) == 0 else { return }

    var record = eventData
    record.append(0x0A)
    var writeSucceeded = false
    record.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else { return }
      var written = 0
      while written < rawBuffer.count {
        let count = Darwin.write(
          descriptor,
          baseAddress.advanced(by: written),
          rawBuffer.count - written
        )
        if count > 0 {
          written += count
          continue
        }
        if count < 0 && errno == EINTR { continue }
        return
      }
      writeSucceeded = true
    }
    // Never leave a partial JSONL record at EOF: the Runner deliberately waits
    // for a newline before consuming a record, so later appends would otherwise
    // be concatenated to the damaged line indefinitely.
    if !writeSucceeded || fsync(descriptor) != 0 {
      // If either the append or its durability barrier fails, remove the
      // incomplete/unconfirmed record before releasing the cross-process lock.
      _ = ftruncate(descriptor, originalFile.st_size)
      _ = fsync(descriptor)
    }
  }

  override func stopTunnel(
    with reason: NEProviderStopReason,
    completionHandler: @escaping () -> Void
  ) {
    let (runtime, pendingCompletion, generation) = cancelStartupAndTakeCore()
    pendingCompletion?(startupCancelledError)
    runtime?.setEventListener(nil)
    runtime?.stopTun()
    clearNetworkSettingsIfCurrent(generation: generation, completion: completionHandler)
  }

  private func appGroupIdentifier() throws -> String {
    if let configured = (protocolConfiguration as? NETunnelProviderProtocol)?
      .providerConfiguration?["appGroupIdentifier"] as? String,
       !configured.isEmpty {
      return configured
    }
    throw ProviderError.missingAppGroupIdentifier
  }

  private func sharedStateURL(appGroupIdentifier: String) throws -> URL {
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupIdentifier
    ) else {
      throw ProviderError.missingAppGroupIdentifier
    }
    let url = container.appendingPathComponent("shared_state.json", isDirectory: false)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw ProviderError.missingSharedState
    }
    return url
  }
}
