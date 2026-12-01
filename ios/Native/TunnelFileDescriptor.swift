import Darwin
import Foundation

/// Locates the utun socket created by NetworkExtension's packet tunnel.
///
/// The returned descriptor remains owned by NetworkExtension. The Go Core
/// must receive a duplicated descriptor and owns/closes only that duplicate.
final class TunnelFileDescriptor {
  enum LookupError: LocalizedError {
    case controlLookupFailed(Int32)
    case descriptorNotFound
    case duplicateFailed(Int32)

    var errorDescription: String? {
      switch self {
      case .controlLookupFailed(let code):
        return "Unable to resolve utun control identifier (errno \(code))."
      case .descriptorNotFound:
        return "NetworkExtension utun file descriptor was not found."
      case .duplicateFailed(let code):
        return "Unable to duplicate utun file descriptor (errno \(code))."
      }
    }
  }

  /// Finds the descriptor whose peer belongs to Apple's utun control socket.
  /// Call only from inside NEPacketTunnelProvider after applying network
  /// settings; scanning descriptors in the containing app is not supported.
  static func find() throws -> Int32 {
    var controlInfo = ctl_info()
    let copyResult = withUnsafeMutablePointer(to: &controlInfo.ctl_name) { pointer in
      pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: pointer.pointee)) {
        strncpy($0, "com.apple.net.utun_control", MemoryLayout.size(ofValue: pointer.pointee))
      }
    }
    _ = copyResult

    var controlLookupAttempted = false
    for fd in Int32(0)...Int32(1024) {
      var address = sockaddr_ctl()
      var length = socklen_t(MemoryLayout<sockaddr_ctl>.size)
      let peerResult = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getpeername(fd, $0, &length)
        }
      }
      guard peerResult == 0, address.sc_family == UInt8(AF_SYSTEM) else { continue }

      if !controlLookupAttempted {
        controlLookupAttempted = true
        guard ioctl(fd, CTLIOCGINFO, &controlInfo) == 0 else {
          throw LookupError.controlLookupFailed(errno)
        }
      }
      if address.sc_id == controlInfo.ctl_id {
        return fd
      }
    }
    throw LookupError.descriptorNotFound
  }

  /// Returns a descriptor for the Core to own. Never pass the original
  /// NetworkExtension descriptor to Go, because MobileStartTun owns its fd.
  static func duplicateForCore(_ networkExtensionFD: Int32) throws -> Int32 {
    let duplicate = Darwin.dup(networkExtensionFD)
    guard duplicate >= 0 else { throw LookupError.duplicateFailed(errno) }
    return duplicate
  }
}
