import UIKit
import Flutter
import FirebaseCore
import MartenCore
import UserNotifications
import workmanager_apple

enum AppBadge {
    static func clear() {
        if #available(iOS 16.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        setupFileManager()
        registerBackgroundRefresh()
        AppBadge.clear()
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        registerHandlers(with: engineBridge.pluginRegistry)
        Self.registerOptionalFirebase(with: engineBridge.pluginRegistry)
        // An update can inherit APNs registration from an older build.
        if !engineBridge.pluginRegistry.hasPlugin("FLTFirebaseCorePlugin"),
           UIApplication.shared.isRegisteredForRemoteNotifications {
            UIApplication.shared.unregisterForRemoteNotifications()
        }
    }
    
    static func registerOptionalFirebase(with registry: FlutterPluginRegistry) {
        guard registry.hasPlugin("FLTFirebaseCorePlugin") else { return }
        let registrar = registry.registrar(forPlugin: "MartenOptionalFirebase")!
        FlutterMethodChannel(name: "app.marten.client/optional_firebase", binaryMessenger: registrar.messenger())
            .setMethodCallHandler { call, result in
                if call.method == "unregister_push" {
                    UIApplication.shared.unregisterForRemoteNotifications()
                    result(nil)
                    return
                }
                guard call.method == "prepare" else { result(FlutterMethodNotImplemented); return }
                do { result(try prepareOptionalFirebase()) }
                catch { result(FlutterError(code: "privacy_gate", message: "Optional data processing is unavailable", details: nil)) }
            }
    }

    func setupFileManager() {
        try? FileManager.default.createDirectory(at: FilePath.workingDirectory, withIntermediateDirectories: true)
        FileManager.default.changeCurrentDirectoryPath(FilePath.sharedDirectory.path)
    }
    
    func registerHandlers(with registry: FlutterPluginRegistry) {
        MethodHandler.register(with: registry.registrar(forPlugin: MethodHandler.name)!)
        PlatformMethodHandler.register(with: registry.registrar(forPlugin: PlatformMethodHandler.name)!)
        FileMethodHandler.register(with: registry.registrar(forPlugin: FileMethodHandler.name)!)
        StatusEventHandler.register(with: registry.registrar(forPlugin: StatusEventHandler.name)!)
        AlertsEventHandler.register(with: registry.registrar(forPlugin: AlertsEventHandler.name)!)
//        LogsEventHandler.register(with: self.registrar(forPlugin: LogsEventHandler.name)!)
//        GroupsEventHandler.register(with: self.registrar(forPlugin: GroupsEventHandler.name)!)
//        ActiveGroupsEventHandler.register(with: self.registrar(forPlugin: ActiveGroupsEventHandler.name)!)
//        StatsEventHandler.register(with: self.registrar(forPlugin: StatsEventHandler.name)!)
    }

    func registerBackgroundRefresh() {
        WorkmanagerPlugin.setPluginRegistrantCallback { registry in
            GeneratedPluginRegistrant.register(with: registry)
            AppDelegate.registerOptionalFirebase(with: registry)
        }
        WorkmanagerPlugin.registerPeriodicTask(
            withIdentifier: "app.marten.client.subscription.refresh",
            frequency: NSNumber(value: 60 * 60)
        )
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
