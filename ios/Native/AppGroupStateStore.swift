import Foundation

/// Minimal App Group persistence shared by the Runner and Packet Tunnel process.
///
/// The App Group identifier is supplied by the host target's build setting or
/// Info.plist; it is deliberately not hard-coded here so signing configuration
/// remains the single source of truth.
final class AppGroupStateStore {
  enum StoreError: LocalizedError {
    case invalidAppGroupIdentifier
    case containerUnavailable
    case invalidSharedState

    var errorDescription: String? {
      switch self {
      case .invalidAppGroupIdentifier:
        return "The App Group identifier is empty."
      case .containerUnavailable:
        return "The App Group container is unavailable. Check entitlements and provisioning."
      case .invalidSharedState:
        return "Shared state must be a valid JSON object."
      }
    }
  }

  private let appGroupIdentifier: String
  private let fileManager: FileManager
  private let fileName = "shared_state.json"

  init(
    appGroupIdentifier: String,
    fileManager: FileManager = .default
  ) {
    self.appGroupIdentifier = appGroupIdentifier
    self.fileManager = fileManager
  }

  func saveSharedState(_ json: String) throws {
    guard !appGroupIdentifier.isEmpty else {
      throw StoreError.invalidAppGroupIdentifier
    }
    guard
      let data = json.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data),
      object is [String: Any]
    else {
      throw StoreError.invalidSharedState
    }

    let url = try sharedStateURL(createContainer: true)
    try data.write(to: url, options: [.atomic])
  }

  func loadSharedState() throws -> Data? {
    let url = try sharedStateURL(createContainer: false)
    guard fileManager.fileExists(atPath: url.path) else {
      return nil
    }
    return try Data(contentsOf: url)
  }

  func clearSharedState() throws {
    let url = try sharedStateURL(createContainer: false)
    guard fileManager.fileExists(atPath: url.path) else {
      return
    }
    try fileManager.removeItem(at: url)
  }

  private func sharedStateURL(createContainer: Bool) throws -> URL {
    guard !appGroupIdentifier.isEmpty else {
      throw StoreError.invalidAppGroupIdentifier
    }
    guard let container = fileManager.containerURL(
      forSecurityApplicationGroupIdentifier: appGroupIdentifier
    ) else {
      throw StoreError.containerUnavailable
    }
    if createContainer {
      try fileManager.createDirectory(
        at: container,
        withIntermediateDirectories: true
      )
    }
    return container.appendingPathComponent(fileName, isDirectory: false)
  }
}
