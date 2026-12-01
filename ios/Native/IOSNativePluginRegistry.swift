import Flutter
import Foundation

/// Called by Runner's Flutter engine setup after the binary messenger exists.
/// The generated Flutter project should invoke this from AppDelegate.
@available(iOS 15.0, *)
enum IOSNativePluginRegistry {
  private static var servicePlugin: IOSServicePlugin?

  static func register(with messenger: FlutterBinaryMessenger) {
    AppGroupPathProvider()?.register(with: messenger)
    servicePlugin = IOSServicePlugin(messenger: messenger)
  }
}
