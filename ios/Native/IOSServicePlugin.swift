import Foundation
import Flutter
import NetworkExtension
import CoreFoundation
import Darwin

/// Implements the exact Dart Service and Core MethodChannel contracts.
/// The Go Core remains inside the Packet Tunnel process; this Runner object
/// only forwards RPC through NETunnelProviderSession.
@available(iOS 15.0, *)
final class IOSServicePlugin {
  private enum PluginError: LocalizedError {
    case missingAppGroupIdentifier
    case missingProviderBundleIdentifier
    case invalidRevision
    case invalidCoreRequest
    case providerUnavailable

    var errorDescription: String? {
      switch self {
      case .missingAppGroupIdentifier:
        return "FlClashAppGroupIdentifier is missing from Runner Info.plist."
      case .missingProviderBundleIdentifier:
        return "FlClashPacketTunnelBundleIdentifier is missing from Runner Info.plist."
      case .invalidRevision:
        return "Service command revision must be an integer."
      case .invalidCoreRequest:
        return "Core invokeMethod argument must be a JSON string."
      case .providerUnavailable:
        return "The FlClash Packet Tunnel provider is not connected."
      }
    }
  }

  private let messenger: FlutterBinaryMessenger
  private let serviceChannel: FlutterMethodChannel
  private let coreChannel: FlutterMethodChannel
  private let appGroupIdentifier: String
  private let providerBundleIdentifier: String
  private let stateStore: AppGroupStateStore
  private let commandState = ServiceCommandState()
  private let queue = DispatchQueue(label: "com.follow.clash.ios-service")
  private var tunnelManager: PacketTunnelManager?
  private var forwardingEvents = false
  private var eventTimer: DispatchSourceTimer?
  // Event-drain state is confined to `queue`; generation invalidates callbacks
  // that were already in flight when Service.shutdown or a later init occurs.
  private var eventDrainInProgress = false
  private var eventDrainGeneration: UInt64 = 0
  // A timed-out Flutter reply may still arrive later. Each delivery attempt
  // gets a token so that only its own live callback can acknowledge the event.
  private var eventDrainAttempt: UInt64 = 0
  private let eventDeliveryTimeout: DispatchTimeInterval = .seconds(15)
  // Serial-queue confined token prevents an async prepare() from reactivating
  // event forwarding after a later shutdown or a newer init request.
  private var serviceLifecycleGeneration: UInt64 = 0
  private var vpnStatusObserver: NSObjectProtocol?
  private var vpnStatusObserverGeneration: UInt64 = 0
  private var vpnConfigurationObserver: NSObjectProtocol?
  private var lastVPNStatus: NEVPNStatus = .invalid

  init?(messenger: FlutterBinaryMessenger, info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
    guard
      let appGroup = info["FlClashAppGroupIdentifier"] as? String,
      !appGroup.isEmpty,
      let provider = info["FlClashPacketTunnelBundleIdentifier"] as? String,
      !provider.isEmpty
    else { return nil }

    self.messenger = messenger
    self.appGroupIdentifier = appGroup
    self.providerBundleIdentifier = provider
    self.stateStore = AppGroupStateStore(appGroupIdentifier: appGroup)
    self.serviceChannel = FlutterMethodChannel(
      name: "com.follow.clash/service",
      binaryMessenger: messenger
    )
    self.coreChannel = FlutterMethodChannel(
      name: "com.follow.clash/core",
      binaryMessenger: messenger
    )
    self.tunnelManager = PacketTunnelManager(
      providerBundleIdentifier: provider,
      appGroupIdentifier: appGroup
    )
    observeVPNConfigurationChanges()
    registerHandlers()
  }

  private func registerHandlers() {
    serviceChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(FlutterMethodNotImplemented); return }
      switch call.method {
      case "init":
        self.initialize(result: result)
      case "shutdown":
        self.shutdown(result: result)
      case "getRunTime":
        self.getRunTime(result: result)
      case "syncState":
        self.syncState(call.arguments, result: result)
      case "start":
        self.start(call.arguments, result: result)
      case "stop":
        self.stop(call.arguments, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    coreChannel.setMethodCallHandler { [weak self] call, result in
      guard let self, call.method == "invokeMethod",
            let request = call.arguments as? String,
            let data = request.data(using: .utf8) else {
        result(FlutterError(code: "INVALID_CORE_REQUEST", message: PluginError.invalidCoreRequest.localizedDescription, details: nil))
        return
      }
      Task {
        do {
          guard let response = try await self.requireTunnelManager().sendProviderMessage(data) else {
            throw PluginError.providerUnavailable
          }
          DispatchQueue.main.async {
            result(FlutterStandardTypedData(bytes: response))
          }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "CORE_UNAVAILABLE", message: error.localizedDescription, details: nil))
          }
        }
      }
    }
  }

  private func initialize(result: @escaping FlutterResult) {
    let generation = queue.sync { () -> UInt64 in
      serviceLifecycleGeneration &+= 1
      return serviceLifecycleGeneration
    }
    Task {
      do {
        try await requireTunnelManager().prepare()
        DispatchQueue.main.async {
          let activated = self.queue.sync { () -> Bool in
            guard self.serviceLifecycleGeneration == generation else { return false }
            self.eventDrainGeneration &+= 1
            self.forwardingEvents = true
            self.startEventPolling()
            return true
          }
          guard activated else {
            result("Service initialization was cancelled.")
            return
          }
          self.observeVPNStatus(adoptExistingConnection: true)
          result("")
        }
      } catch {
        DispatchQueue.main.async { result(error.localizedDescription) }
      }
    }
  }

  private func shutdown(result: @escaping FlutterResult) {
    // The Flutter shutdown reply is sent only after the serial queue has
    // invalidated any in-flight drain. A callback queued later sees the new
    // generation and cannot acknowledge an event from the previous lifetime.
    queue.sync {
      serviceLifecycleGeneration &+= 1
      eventDrainGeneration &+= 1
      forwardingEvents = false
      eventDrainInProgress = false
      eventTimer?.cancel()
      eventTimer = nil
    }
    vpnStatusObserverGeneration &+= 1
    if let vpnStatusObserver {
      NotificationCenter.default.removeObserver(vpnStatusObserver)
      self.vpnStatusObserver = nil
    }
    lastVPNStatus = .invalid
    result(true)
  }

  private func getRunTime(result: @escaping FlutterResult) {
    Task {
      do {
        let manager = try await requireTunnelManager()
        if manager.status == .invalid { try await manager.prepare() }
        DispatchQueue.main.async { result(manager.runTimeMilliseconds) }
      } catch {
        DispatchQueue.main.async { result(Int64(0)) }
      }
    }
  }

  private func syncState(_ argument: Any?, result: @escaping FlutterResult) {
    guard let json = argument as? String else {
      result("Shared state must be a JSON string.")
      return
    }
    do {
      try stateStore.saveSharedState(json)
      result("")
    } catch {
      result(error.localizedDescription)
    }
  }

  private func start(_ argument: Any?, result: @escaping FlutterResult) {
    guard let revision = integerArgument(argument) else {
      result(FlutterError(code: "INVALID_REVISION", message: PluginError.invalidRevision.localizedDescription, details: nil))
      return
    }
    guard commandState.acceptStart(revision: revision) else {
      result(false)
      return
    }
    Task {
      do {
        let manager = try await requireTunnelManager()
        try await manager.prepare()
        DispatchQueue.main.async {
          // A stop/newer start may have arrived while preferences were loading.
          // Do not let this stale asynchronous continuation start the VPN.
          guard self.commandState.isCurrent(revision: revision, startRequested: true) else {
            result(true)
            return
          }
          do {
            try manager.startPrepared(revision: revision)
            result(true)
          } catch {
            if let report = self.commandState.complete(revision: revision, failure: "service") {
              self.serviceChannel.invokeMethod("stopped", arguments: report)
            }
            result(false)
          }
        }
      } catch {
        DispatchQueue.main.async {
          if let report = self.commandState.complete(revision: revision, failure: "service") {
            self.serviceChannel.invokeMethod("stopped", arguments: report)
          }
          result(false)
        }
      }
    }
  }

  private func stop(_ argument: Any?, result: @escaping FlutterResult) {
    guard let revision = integerArgument(argument) else {
      result(FlutterError(code: "INVALID_REVISION", message: PluginError.invalidRevision.localizedDescription, details: nil))
      return
    }
    guard commandState.acceptStop(revision: revision) else {
      result(false)
      return
    }
    Task {
      do {
        let manager = try await requireTunnelManager()
        try await manager.prepare()
        DispatchQueue.main.async {
          // Ignore a delayed stop if a newer start has superseded it.
          guard self.commandState.isCurrent(revision: revision, startRequested: false) else {
            result(true)
            return
          }
          manager.stop()
          if let report = self.commandState.complete(revision: revision) {
            self.serviceChannel.invokeMethod("stopped", arguments: report)
          }
          result(true)
        }
      } catch {
        DispatchQueue.main.async {
          // Preference preparation failed before stopVPNTunnel could be
          // issued. Restore the desired-running bit only if this stop is
          // still the newest command; a newer start/stop must win.
          _ = self.commandState.restoreStartRequest(revision: revision)
          result(false)
        }
      }
    }
  }

  private func requireTunnelManager() async throws -> PacketTunnelManager {
    if let tunnelManager { return tunnelManager }
    throw PluginError.missingProviderBundleIdentifier
  }

  private func integerArgument(_ value: Any?) -> Int? {
    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
      return number.intValue
    }
    return nil
  }

  /// Mirrors Android ServiceState's asynchronous stopped notification. A
  /// spontaneous disconnect must reach Dart, but a user-requested stop must
  /// not be reported as a failed start.
  /// NetworkExtension preferences can be changed or removed outside this
  /// process. Drop the cached manager and rebind the status observer to the
  /// freshly loaded connection when the Service is active.
  private func observeVPNConfigurationChanges() {
    vpnConfigurationObserver = NotificationCenter.default.addObserver(
      forName: .NEVPNConfigurationChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.handleVPNConfigurationChange()
    }
  }

  private func handleVPNConfigurationChange() {
    let shouldReobserve = vpnStatusObserver != nil
    vpnStatusObserverGeneration &+= 1
    if let vpnStatusObserver {
      NotificationCenter.default.removeObserver(vpnStatusObserver)
      self.vpnStatusObserver = nil
    }
    lastVPNStatus = .invalid
    guard let manager = tunnelManager else { return }
    manager.invalidatePreferencesCache()
    guard shouldReobserve else { return }

    let generation = queue.sync { serviceLifecycleGeneration }
    Task {
      do {
        try await manager.prepare()
        DispatchQueue.main.async {
          let stillActive = self.queue.sync {
            self.serviceLifecycleGeneration == generation && self.forwardingEvents
          }
          guard stillActive else { return }
          self.observeVPNStatus()
        }
      } catch {
        // Leave the observer detached; the next Service.init retries the
        // preference load and installs an observer on the current connection.
      }
    }
  }

  private func observeVPNStatus(adoptExistingConnection: Bool = false) {
    guard vpnStatusObserver == nil,
          let connection = tunnelManager?.vpnConnection else { return }
    vpnStatusObserverGeneration &+= 1
    let observerGeneration = vpnStatusObserverGeneration
    vpnStatusObserver = NotificationCenter.default.addObserver(
      forName: .NEVPNStatusDidChange,
      object: connection,
      queue: .main
    ) { [weak self] _ in
      guard let self,
            self.vpnStatusObserverGeneration == observerGeneration,
            self.tunnelManager?.vpnConnection === connection else { return }
      let status = connection.status
      // NetworkExtension may publish an intermediate .disconnecting
      // notification before the terminal .disconnected notification. Keep
      // that transition armed so the final state still reaches Dart.
      let wasActive = self.lastVPNStatus == .connecting ||
        self.lastVPNStatus == .connected ||
        self.lastVPNStatus == .reasserting ||
        self.lastVPNStatus == .disconnecting
      self.lastVPNStatus = status
      guard wasActive,
            status == .disconnected || status == .invalid else { return }
      self.reportUnexpectedDisconnect()
    }

    // The Runner may have been suspended while NetworkExtension changed
    // state. Subscribe first, then reconcile the current status so a terminal
    // transition that happened while no observer was installed is not lost.
    lastVPNStatus = connection.status
    if adoptExistingConnection && (
      lastVPNStatus == .connected ||
      lastVPNStatus == .connecting ||
      lastVPNStatus == .reasserting
    ) {
      // NetworkExtension can keep the Packet Tunnel alive after iOS kills
      // the containing Runner. Re-adopt that session so future disconnects
      // are delivered to the newly-created Dart Service instance.
      let revision = commandState.adoptCurrentConnection()
      serviceChannel.invokeMethod("restored", arguments: revision)
    } else if lastVPNStatus == .disconnected || lastVPNStatus == .invalid {
      reportUnexpectedDisconnect()
    }
  }

  private func reportUnexpectedDisconnect() {
    guard let report = commandState.completeCurrentStart(failure: "service") else { return }
    serviceChannel.invokeMethod("stopped", arguments: report)
  }

  private func startEventPolling() {
    guard eventTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(300))
    timer.setEventHandler { [weak self] in self?.drainCoreEvents() }
    eventTimer = timer
    timer.resume()
  }

  private func drainCoreEvents() {
    guard forwardingEvents, !eventDrainInProgress,
          let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
          ) else { return }
    let generation = eventDrainGeneration
    let url = container.appendingPathComponent("core_events.jsonl", isDirectory: false)
    let cursorURL = container.appendingPathComponent("core_events.cursor", isDirectory: false)
    guard let handle = try? FileHandle(forReadingFrom: url) else { return }
    defer { try? handle.close() }

    let descriptor = handle.fileDescriptor
    guard flock(descriptor, LOCK_SH) == 0 else { return }
    var records: [(Data, UInt64)] = []
    do {
      let size = try handle.seekToEnd()
      var cursor = readEventCursor(at: cursorURL)
      if cursor > size { cursor = 0 }
      try handle.seek(toOffset: cursor)
      let bytes = try handle.readToEnd() ?? Data()
      if let lastNewline = bytes.lastIndex(of: 0x0A) {
        let completeBytes = bytes.prefix(through: lastNewline)
        var lines = completeBytes.split(
          separator: 0x0A,
          omittingEmptySubsequences: false
        )
        // The final newline terminates the last record; do not count the
        // synthetic trailing empty split component as an extra byte.
        if lines.last?.isEmpty == true { lines.removeLast() }
        var nextOffset = cursor
        for line in lines {
          nextOffset += UInt64(line.count + 1)
          // Keep empty lines in sequence too: their cursor position must
          // not advance past an earlier event that Dart has not acknowledged.
          records.append((Data(line), nextOffset))
        }
      }
    } catch {
      _ = flock(descriptor, LOCK_UN)
      return
    }
    _ = flock(descriptor, LOCK_UN)

    guard !records.isEmpty else {
      compactConsumedEvents(at: url, cursorURL: cursorURL)
      return
    }
    eventDrainInProgress = true
    deliverCoreEvents(records, index: 0, cursorURL: cursorURL, generation: generation)
  }

  private func readEventCursor(at url: URL) -> UInt64 {
    guard let data = try? Data(contentsOf: url),
          let value = String(data: data, encoding: .utf8),
          let offset = UInt64(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      return 0
    }
    return offset
  }

  /// Persist cursor replacement in crash-safe order: write and fsync a
  /// sibling temporary file, atomically rename it, then fsync the directory.
  /// A crash can therefore leave either the old or new complete cursor, never
  /// a partially-written decimal offset.
  private func writeEventCursor(_ offset: UInt64, to url: URL) throws {
    let directoryURL = url.deletingLastPathComponent()
    let temporaryURL = directoryURL.appendingPathComponent(
      ".\(url.lastPathComponent).\(UUID().uuidString).tmp",
      isDirectory: false
    )
    let descriptor = Darwin.open(
      temporaryURL.path,
      O_WRONLY | O_CREAT | O_EXCL,
      S_IRUSR | S_IWUSR
    )
    guard descriptor >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var descriptorOpen = true
    defer {
      if descriptorOpen { _ = close(descriptor) }
      _ = unlink(temporaryURL.path)
    }

    let data = Data(String(offset).utf8)
    try data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
      }
      var written = 0
      while written < rawBuffer.count {
        let count = Darwin.write(
          descriptor,
          baseAddress.advanced(by: written),
          rawBuffer.count - written
        )
        if count > 0 {
          written += count
        } else if count < 0 && errno == EINTR {
          continue
        } else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
      }
    }

    guard fsync(descriptor) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard close(descriptor) == 0 else {
      descriptorOpen = false
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    descriptorOpen = false

    guard Darwin.rename(temporaryURL.path, url.path) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    let directoryDescriptor = Darwin.open(directoryURL.path, O_RDONLY)
    guard directoryDescriptor >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { _ = close(directoryDescriptor) }
    guard fsync(directoryDescriptor) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  private func deliverCoreEvents(
    _ records: [(Data, UInt64)],
    index: Int,
    cursorURL: URL,
    generation: UInt64
  ) {
    guard forwardingEvents, eventDrainGeneration == generation else { return }
    guard index < records.count else {
      eventDrainInProgress = false
      if let container = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupIdentifier
      ) {
        compactConsumedEvents(
          at: container.appendingPathComponent("core_events.jsonl", isDirectory: false),
          cursorURL: cursorURL
        )
      }
      return
    }

    let (data, nextOffset) = records[index]
    if data.isEmpty {
      do {
        try writeEventCursor(nextOffset, to: cursorURL)
        deliverCoreEvents(records, index: index + 1, cursorURL: cursorURL, generation: generation)
      } catch {
        eventDrainInProgress = false
      }
      return
    }
    eventDrainAttempt &+= 1
    let attempt = eventDrainAttempt
    let payload = FlutterStandardTypedData(bytes: data)

    // Flutter's reply callback normally arrives quickly, but a missing or
    // wedged Dart handler must not permanently block the serial event drain.
    // A timeout releases this attempt; a later retry may duplicate work if the
    // original Dart handler was still executing, which is consistent with the
    // queue's at-least-once contract.
    queue.asyncAfter(deadline: .now() + eventDeliveryTimeout) {
      guard self.forwardingEvents,
            self.eventDrainGeneration == generation,
            self.eventDrainInProgress,
            self.eventDrainAttempt == attempt else { return }
      self.eventDrainAttempt &+= 1
      self.eventDrainInProgress = false
    }

    DispatchQueue.main.async {
      self.serviceChannel.invokeMethod("event", arguments: payload) { response in
        self.queue.async {
          // Only the current attempt may acknowledge. This also rejects late
          // replies after timeout, retry, shutdown, or reinitialization.
          guard self.forwardingEvents,
                self.eventDrainGeneration == generation,
                self.eventDrainInProgress,
                self.eventDrainAttempt == attempt else { return }
          if let error = response as? FlutterError,
             error.code == "INVALID_CORE_EVENT" {
            do {
              guard let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: self.appGroupIdentifier
              ) else { throw PluginError.providerUnavailable }
              try self.appendDeadLetter(data, in: container)
              try self.writeEventCursor(nextOffset, to: cursorURL)
              self.eventDrainAttempt &+= 1
              self.deliverCoreEvents(records, index: index + 1, cursorURL: cursorURL, generation: generation)
            } catch {
              self.eventDrainAttempt &+= 1
              self.eventDrainInProgress = false
            }
            return
          }
          if response is FlutterError ||
              (response as AnyObject?) === FlutterMethodNotImplemented {
            self.eventDrainAttempt &+= 1
            self.eventDrainInProgress = false
            return
          }
          do {
            try self.writeEventCursor(nextOffset, to: cursorURL)
            self.eventDrainAttempt &+= 1
            self.deliverCoreEvents(records, index: index + 1, cursorURL: cursorURL, generation: generation)
          } catch {
            self.eventDrainAttempt &+= 1
            self.eventDrainInProgress = false
          }
        }
      }
    }
  }

  /// Preserve a poison event before acknowledging it, so one malformed
  /// envelope cannot permanently block the durable queue.
  private func appendDeadLetter(_ data: Data, in directoryURL: URL) throws {
    let url = directoryURL.appendingPathComponent("core_events.deadletter.jsonl", isDirectory: false)
    let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { _ = close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { _ = flock(descriptor, LOCK_UN) }

    var originalInfo = stat()
    guard fstat(descriptor, &originalInfo) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let originalLength = originalInfo.st_size

    // Base64 keeps arbitrary original bytes lossless while retaining a
    // newline-delimited archive format. Roll back a partial append so a retry
    // cannot concatenate a second record onto a truncated first record.
    let line = Data(data.base64EncodedString().utf8) + Data([0x0A])
    do {
      try line.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        }
        var written = 0
        while written < rawBuffer.count {
          let count = Darwin.write(descriptor, baseAddress.advanced(by: written), rawBuffer.count - written)
          if count > 0 {
            written += count
          } else if count < 0 && errno == EINTR {
            continue
          } else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          }
        }
      }
      guard fsync(descriptor) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    } catch {
      _ = ftruncate(descriptor, originalLength)
      _ = fsync(descriptor)
      throw error
    }
    // The archive may have been created by this append. Sync the containing
    // directory before allowing the source cursor to advance.
    let directoryDescriptor = Darwin.open(directoryURL.path, O_RDONLY)
    guard directoryDescriptor >= 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { _ = close(directoryDescriptor) }
    guard fsync(directoryDescriptor) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  private func compactConsumedEvents(at url: URL, cursorURL: URL) {
    let descriptor = open(url.path, O_RDWR)
    guard descriptor >= 0 else { return }
    defer { _ = close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { return }
    defer { _ = flock(descriptor, LOCK_UN) }

    var fileInfo = stat()
    guard fstat(descriptor, &fileInfo) == 0 else { return }
    let cursor = readEventCursor(at: cursorURL)
    guard cursor > 0, UInt64(fileInfo.st_size) == cursor else { return }

    // The exclusive lock excludes extension appends. Truncate first, then reset
    // the cursor; after a crash between these operations, cursor > size is
    // detected and safely reset by the next drain.
    guard ftruncate(descriptor, 0) == 0 else { return }
    // Make the empty event log durable before publishing cursor zero. If the
    // process dies between these steps, cursor > file size is safely reset.
    guard fsync(descriptor) == 0 else { return }
    try? writeEventCursor(0, to: cursorURL)
  }
}
