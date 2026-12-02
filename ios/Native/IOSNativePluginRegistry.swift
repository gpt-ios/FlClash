import Flutter
import Foundation

/// Called by Runner's Flutter engine setup after the binary messenger exists.
/// The generated Flutter project should invoke this from AppDelegate.
@available(iOS 15.0, *)
enum IOSNativePluginRegistry {
  private static var servicePlugin: IOSServicePlugin?
  private static var appGroupPathProvider: AppGroupPathProvider?

  static func register(with messenger: FlutterBinaryMessenger) {
    let pathProvider = AppGroupPathProvider()
    pathProvider?.register(with: messenger)
    appGroupPathProvider = pathProvider
    servicePlugin = IOSServicePlugin(messenger: messenger)
  }
}
