import Foundation
import Flutter

/// Exposes the signed App Group container path to Flutter.
///
/// The same App Group must be enabled for the Runner and Packet Tunnel
/// extension. The identifier is read from the Runner's Info.plist so it is
/// not duplicated or tied to a particular developer Team ID.
final class AppGroupPathProvider {
  enum ProviderError: LocalizedError {
    case missingIdentifier
    case containerUnavailable

    var errorDescription: String? {
      switch self {
      case .missingIdentifier:
        return "FlClashAppGroupIdentifier is missing from Info.plist."
      case .containerUnavailable:
        return "The App Group container is unavailable. Check entitlements and provisioning."
      }
    }
  }

  private let appGroupIdentifier: String

  init?(infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
    guard
      let identifier = infoDictionary["FlClashAppGroupIdentifier"] as? String,
      !identifier.isEmpty
    else {
      return nil
    }
    self.appGroupIdentifier = identifier
  }

  func containerPath() throws -> String {
    guard let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupIdentifier
    ) else {
      throw ProviderError.containerUnavailable
    }
    return container.path
  }

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "com.follow.clash/app_group",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "getContainerPath" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let self else {
        result(FlutterError(
          code: "APP_GROUP_UNAVAILABLE",
          message: "App Group path provider is unavailable.",
          details: nil
        ))
        return
      }
      do {
        result(try self.containerPath())
      } catch {
        result(FlutterError(
          code: "APP_GROUP_UNAVAILABLE",
          message: error.localizedDescription,
          details: nil
        ))
      }
    }
  }
}
