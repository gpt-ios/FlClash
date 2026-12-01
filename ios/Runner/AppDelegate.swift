import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// Register against the implicit engine's application registrar. Looking up
  /// window.rootViewController during didFinishLaunching is not reliable when
  /// Flutter's scene/implicit-engine lifecycle has not created the window yet.
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if #available(iOS 15.0, *) {
      IOSNativePluginRegistry.register(
        with: engineBridge.applicationRegistrar.messenger()
      )
    }
  }
}
