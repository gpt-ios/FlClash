import Foundation

/// Thread-safe command revision state shared by Flutter callbacks and VPN
/// status notifications. The lock protects only the small state transition;
/// never call Flutter or NetworkExtension APIs while holding it.
final class ServiceCommandState {
  private let lock = NSLock()
  private var storedRevision: Int = 0
  private var storedStartRequested = false
  private var stoppedReportSent = false

  var revision: Int {
    lock.lock()
    defer { lock.unlock() }
    return storedRevision
  }

  var startRequested: Bool {
    lock.lock()
    defer { lock.unlock() }
    return storedStartRequested
  }

  @discardableResult
  func acceptStart(revision newRevision: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard newRevision > storedRevision else { return false }
    storedRevision = newRevision
    storedStartRequested = true
    stoppedReportSent = false
    return true
  }

  @discardableResult
  func acceptStop(revision newRevision: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard newRevision > storedRevision else { return false }
    storedRevision = newRevision
    storedStartRequested = false
    stoppedReportSent = false
    return true
  }

  /// Completes the current tunnel attempt and produces the exact map expected
  /// by Dart's stopped method handler. Stale completions are ignored.
  func complete(revision completedRevision: Int, failure: String? = nil)
    -> [String: Any]? {
    lock.lock()
    defer { lock.unlock() }
    guard completedRevision == storedRevision, !stoppedReportSent else { return nil }
    storedStartRequested = false
    stoppedReportSent = true
    return [
      "revision": storedRevision,
      "failure": failure as Any? ?? NSNull(),
    ]
  }

  /// Atomically completes whichever start is current when an unexpected
  /// terminal VPN status is observed. Keeping the desired-state check and
  /// revision capture under one lock prevents a newer start from being
  /// mistaken for the attempt that just disconnected.
  func completeCurrentStart(failure: String) -> [String: Any]? {
    lock.lock()
    defer { lock.unlock() }
    guard storedStartRequested, !stoppedReportSent else { return nil }
    storedStartRequested = false
    stoppedReportSent = true
    return [
      "revision": storedRevision,
      "failure": failure,
    ]
  }

  /// Adopts a tunnel that NetworkExtension kept alive while the Runner
  /// process was absent. Preserve the current command revision so subsequent
  /// stopped reports match the Dart Service instance after restoration.
  func adoptCurrentConnection() -> Int {
    lock.lock()
    defer { lock.unlock() }
    storedStartRequested = true
    stoppedReportSent = false
    return storedRevision
  }

  /// Restores the desired-running state when a stop command could not
  /// even be issued (for example, preference preparation failed). A newer
  /// command or a completed transition always wins.
  @discardableResult
  func restoreStartRequest(revision candidate: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard candidate == storedRevision, !storedStartRequested, !stoppedReportSent else {
      return false
    }
    storedStartRequested = true
    return true
  }

  /// Used after asynchronous preparation to discard work superseded by a
  /// newer user command.
  func isCurrent(revision candidate: Int, startRequested: Bool) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return candidate == storedRevision && storedStartRequested == startRequested
  }
}
