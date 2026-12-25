import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let screen = UIScreen.main.nativeBounds.size
    let photos = PhotoChannel(library: PhotoLibrary(
      screen: (long: Int(max(screen.width, screen.height)), short: Int(min(screen.width, screen.height)))))
    FlutterMethodChannel(name: "optimg/photos", binaryMessenger: engineBridge.applicationRegistrar.messenger())
      .setMethodCallHandler(photos.handle)
  }
}
