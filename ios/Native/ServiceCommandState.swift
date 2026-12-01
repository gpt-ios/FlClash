import Foundation

/// Serializes the command revision and desired running state shared by the
/// Flutter service channel and the Packet Tunnel coordinator.
///
/// Calls should be made on the coordinator's serial queue. The revision check
/// prevents a delayed start/stop command from overriding a newer user intent.
final class ServiceCommandState {
  private(set) var revision: Int = 0
  private(set) var startRequested = false
  private var stoppedReportSent = false

  @discardableResult
  func acceptStart(revision newRevision: Int) -> Bool {
    guard newRevision > revision else { return false }
    revision = newRevision
    startRequested = true
    stoppedReportSent = false
    return true
  }

  @discardableResult
  func acceptStop(revision newRevision: Int) -> Bool {
    guard newRevision > revision else { return false }
    revision = newRevision
    startRequested = false
    stoppedReportSent = false
    return true
  }

  /// Completes the current tunnel attempt and produces the exact map expected
  /// by Dart's stopped method handler. Stale completions are ignored.
  func complete(revision completedRevision: Int, failure: String? = nil)
    -> [String: Any]? {
    guard completedRevision == revision, !stoppedReportSent else { return nil }
    startRequested = false
    stoppedReportSent = true
    return [
      "revision": revision,
      "failure": failure as Any? ?? NSNull(),
    ]
  }
}
