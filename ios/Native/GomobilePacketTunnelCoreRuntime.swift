import ClashCore
import Foundation

/// Retains one-shot gomobile callbacks until Go calls back. The Go API does not
/// provide a cancellation handle, so releasing these objects before completion
/// would leave Go holding a dangling Objective-C protocol reference.
private final class IOSCoreResultHandler: NSObject, MobileResultHandlerProtocol {
  private let completion: (Data) -> Void
  private let didFinish: () -> Void
  private let lock = NSLock()
  private var completed = false

  init(
    completion: @escaping (Data) -> Void,
    didFinish: @escaping () -> Void
  ) {
    self.completion = completion
    self.didFinish = didFinish
  }

  func onResult(_ data: Data?) throws {
    lock.lock()
    guard !completed else {
      lock.unlock()
      return
    }
    completed = true
    lock.unlock()

    defer { didFinish() }
    autoreleasepool {
      completion(data ?? Data())
    }
  }
}

/// The iOS implementation intentionally has no Android process-owner lookup
/// or socket-protection operation.
private final class IOSCoreTunHandler: NSObject, MobileTunHandlerProtocol {
  private let callbacks: PacketTunnelTunCallbacks

  init(callbacks: PacketTunnelTunCallbacks) {
    self.callbacks = callbacks
  }

  func protect(_ fd: Int32, ret0_: UnsafeMutablePointer<ObjCBool>?) throws {
    ret0_?.pointee = ObjCBool(callbacks.protect(fd))
  }

  func resolvePackage(_ uid: Int32, error: NSErrorPointer) -> String {
    callbacks.resolvePackage(uid: uid)
  }

  func resolveUid(
    _ protocol: Int32,
    source: String?,
    target: String?,
    ret0_: UnsafeMutablePointer<Int32>?
  ) throws {
    ret0_?.pointee = callbacks.resolveUid(
      protocol: `protocol`,
      source: source ?? "",
      target: target ?? ""
    )
  }
}

/// Persistent event callback. Its lifetime is controlled by
/// MobileSetEventListener(nil), not by an individual event delivery.
private final class IOSCoreEventHandler: NSObject, MobileResultHandlerProtocol {
  private let listener: (Data) -> Void

  init(listener: @escaping (Data) -> Void) {
    self.listener = listener
  }

  func onResult(_ data: Data?) throws {
    guard let data else { return }
    autoreleasepool { listener(data) }
  }
}

/// Concrete bridge between the provider's stable Swift abstraction and the
/// generated gomobile API from core/mobile.
final class GomobilePacketTunnelCoreRuntime: PacketTunnelCoreRuntime {
  private let handlerLock = NSLock()
  private var resultHandlers: [UUID: IOSCoreResultHandler] = [:]
  private var eventHandler: IOSCoreEventHandler?
  private var tunHandler: IOSCoreTunHandler?

  private func makeResultHandler(
    completion: @escaping (Data) -> Void
  ) -> (UUID, IOSCoreResultHandler) {
    let identifier = UUID()
    let handler = IOSCoreResultHandler(
      completion: completion,
      didFinish: { [weak self] in
        self?.releaseResultHandler(identifier)
      }
    )
    handlerLock.lock()
    resultHandlers[identifier] = handler
    handlerLock.unlock()
    return (identifier, handler)
  }

  private func releaseResultHandler(_ identifier: UUID) {
    handlerLock.lock()
    resultHandlers.removeValue(forKey: identifier)
    handlerLock.unlock()
  }

  func quickSetup(
    initParameters: String,
    setupParameters: String,
    completion: @escaping (String?) -> Void
  ) {
    let (_, handler) = makeResultHandler { data in
      completion(String(data: data, encoding: .utf8) ?? "Core returned a non-UTF-8 setup result.")
    }
    MobileQuickSetup(initParameters, setupParameters, handler)
  }

  func startTun(
    fileDescriptor: Int32,
    callbacks: PacketTunnelTunCallbacks,
    stack: String,
    address: String,
    dns: String,
    options: String
  ) -> Bool {
    // The generated callback protocol is implemented directly so gobind sees
    // the exact selectors and return conventions it generated.
    let handler = IOSCoreTunHandler(callbacks: callbacks)
    handlerLock.lock()
    tunHandler = handler
    handlerLock.unlock()

    let started = MobileStartTun(
      fileDescriptor,
      handler,
      stack,
      address,
      dns,
      options
    )
    if !started {
      handlerLock.lock()
      tunHandler = nil
      handlerLock.unlock()
    }
    return started
  }

  func invokeMethod(
    request: String,
    completion: @escaping (Data?) -> Void
  ) {
    // Keep this runtime alive with its retained handler until Go replies,
    // even if stopTunnel releases the provider's primary Core reference.
    let (_, handler) = makeResultHandler { [self] data in completion(data) }
    MobileInvokeMethod(request, handler)
  }

  func setEventListener(_ listener: ((Data) -> Void)?) {
    handlerLock.lock()
    let handler: IOSCoreEventHandler?
    if let listener {
      handler = IOSCoreEventHandler(listener: listener)
    } else {
      handler = nil
    }
    eventHandler = handler
    handlerLock.unlock()
    MobileSetEventListener(handler)
  }

  func stopTun() {
    setEventListener(nil)
    MobileStopTun()
    handlerLock.lock()
    tunHandler = nil
    handlerLock.unlock()
  }
}

/// Registration is lazy but guaranteed to run before PacketTunnelProvider
/// asks the registry for its Core runtime factory.
enum PacketTunnelCoreRuntimeRegistration {
  static let registered: Void = {
    PacketTunnelCoreRuntimeRegistry.factory = {
      GomobilePacketTunnelCoreRuntime()
    }
  }()
}
