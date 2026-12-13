import Cocoa
import FlutterMacOS
import FirebaseCore
import window_manager
import LaunchAtLogin

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    MartenTunBridge.shared.install()
    let flutterViewController = FlutterViewController()
    MartenNetworkDiagnostics.start(messenger: flutterViewController.engine.binaryMessenger)
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)


 // Add FlutterMethodChannel platform code
    FlutterMethodChannel(
      name: "launch_at_startup", binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    .setMethodCallHandler { (_ call: FlutterMethodCall, result: @escaping FlutterResult) in
      switch call.method {
      case "launchAtStartupIsEnabled":
        result(LaunchAtLogin.isEnabled)
      case "launchAtStartupSetEnabled":
        if let arguments = call.arguments as? [String: Any] {
          LaunchAtLogin.isEnabled = arguments["setEnabledValue"] as! Bool
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    //
    FlutterMethodChannel(name: "app.marten.client/optional_firebase",
                         binaryMessenger: flutterViewController.engine.binaryMessenger)
      .setMethodCallHandler { call, result in
        guard call.method == "prepare" else { result(FlutterMethodNotImplemented); return }
        do { result(try prepareOptionalFirebase()) }
        catch { result(FlutterError(code: "privacy_gate", message: "Optional data processing is unavailable", details: nil)) }
      }
    FlutterMethodChannel(name: "app.marten.client/desktop_vpn",
                         binaryMessenger: flutterViewController.engine.binaryMessenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "prepareTun":
          MartenTunBridge.shared.prepare(language: UserDefaults.standard.string(forKey: "flutter.locale") ?? Locale.current.languageCode ?? "en", result: result)
        case "cleanupTun": MartenTunBridge.shared.cleanup(result: result)
        case "protectionState": MartenTunBridge.shared.protectionState(result: result)
        case "releaseProtection": MartenTunBridge.shared.releaseProtection(result: result)
        case "verifyTun": MartenTunBridge.shared.verify(result: result)
        default: result(FlutterMethodNotImplemented)
        }
      }
    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }

  // window manager hidden at launch
  override public func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    super.order(place, relativeTo: otherWin)
    hiddenWindowAtLaunch()
  }
}

// Optional SDKs remain unconfigured until an explicit, persisted choice. The
// Firebase plist has a non-default name to prevent FlutterFire eager startup.
private func prepareOptionalFirebase() throws -> [String: Any] {
    let preferences = UserDefaults.standard
    let accepted = preferences.integer(forKey: "flutter.privacy_disclosure_version") == 1
    let diagnostics = accepted && preferences.integer(forKey: "flutter.crash_reporting_consent_version") == 1
        && preferences.bool(forKey: "flutter.enable_analytics")
    let push = accepted && preferences.bool(forKey: "flutter.subscription_push_consent")
    guard accepted && (diagnostics || push),
          let path = Bundle.main.path(forResource: "MartenFirebase-Info", ofType: "plist"),
          let options = NSDictionary(contentsOfFile: path) as? [String: Any] else {
        throw NSError(domain: "MartenPrivacy", code: 1)
    }
    // Another Flutter engine can attach to an already configured native app.
    // Never migrate SDK storage or reset a live instance during that attachment.
    if FirebaseApp.app() == nil {
        // Firebase persists auto-init separately from the app's switches. Reset it
        // before configuration so a previous version cannot restore early uploads.
        preferences.set(false, forKey: "com.firebase.messaging.auto-init.enabled")
        let migrated = preferences.bool(forKey: "marten.firebase_privacy_migrated_v1")
        if !diagnostics || !migrated {
            let manager = FileManager.default
            var support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
            #if os(macOS)
            support.appendPathComponent(Bundle.main.bundleIdentifier!)
            #endif
            // The SDK's sticky collection override lives here. Remove it before
            // Firebase exists; the bundled false default then governs push-only use.
            let crashDirectory = support.appendingPathComponent("com.crashlytics")
            if manager.fileExists(atPath: crashDirectory.path) { try manager.removeItem(at: crashDirectory) }
            if !migrated {
                let caches = try manager.url(for: .cachesDirectory, in: .userDomainMask,
                                             appropriateFor: nil, create: false)
                let oldReports = caches.appendingPathComponent("com.crashlytics.data")
                if manager.fileExists(atPath: oldReports.path) { try manager.removeItem(at: oldReports) }
                preferences.set(true, forKey: "marten.firebase_privacy_migrated_v1")
            }
        }
    }
    return options
}
