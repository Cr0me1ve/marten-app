import AppKit
import FlutterMacOS
import OSLog
import SystemConfiguration

// The dynamic store and the last snapshot are confined to the observer queue.
final class MartenNetworkDiagnostics: NSObject, FlutterStreamHandler, @unchecked Sendable {
    static let log = Logger(subsystem: "app.marten.client", category: "vpn-network")
    private static let ipv4Key = "State:/Network/Global/IPv4"
    private static let ipv6Key = "State:/Network/Global/IPv6"
    private static let linkPattern = "^State:/Network/Interface/[^/]+/Link$"
    private static let interfaceAddressPattern = "^State:/Network/Interface/[^/]+/(IPv4|IPv6)$"
    private static let serviceAddressPattern = "^State:/Network/Service/[^/]+/(IPv4|IPv6)$"

    private enum Link: String {
        case up, down, unknown, absent
    }

    private enum PrimaryInterface: String {
        case wifi, ethernet, tunnel, other, none
    }

    private struct Snapshot: Equatable {
        let wifi: Link
        let ipv4: PrimaryInterface
        let ipv6: PrimaryInterface
    }

    @MainActor private static let shared = MartenNetworkDiagnostics()
    private let queue = DispatchQueue(label: "app.marten.client.network-diagnostics", qos: .utility)
    private var store: SCDynamicStore?
    private var lastSnapshot: Snapshot?
    private var snapshotUnavailable = false
    private var lastPhysicalPath: [String]?
    @MainActor private var availabilitySink: FlutterEventSink?
    @MainActor private var lastAvailability: Bool?
    @MainActor private var sleeping = false
    @MainActor private var channel: FlutterEventChannel?

    @MainActor static func start(messenger: FlutterBinaryMessenger) {
        let channel = FlutterEventChannel(name: "app.marten.client/desktop_vpn.network", binaryMessenger: messenger)
        channel.setStreamHandler(shared)
        shared.channel = channel
    }

    @MainActor private override init() {
        super.init()
        // The shared monitor and its observers live for the Runner process.
        let notifications = NSWorkspace.shared.notificationCenter
        _ = notifications.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            Self.log.notice("event=system_sleep")
            MartenTunBridge.shared.invalidateRouteProof()
            DispatchQueue.main.async {
                self?.sleeping = true
                self?.publishAvailability(false)
            }
        }
        _ = notifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            Self.log.notice("event=system_wake")
            MartenTunBridge.shared.invalidateRouteProof()
            DispatchQueue.main.async { self?.sleeping = false }
            self?.queue.async { [weak self] in
                guard let self else { return }
                guard let store = self.store else {
                    // Without configd a bounded route proof is still possible.
                    DispatchQueue.main.async { self.publishAvailability(true) }
                    return
                }
                self.recordNetwork(store, afterWake: true)
            }
        }
        queue.async { self.observeNetwork() }
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        DispatchQueue.main.async {
            self.availabilitySink = events
            if let available = self.lastAvailability { events(available) }
        }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        DispatchQueue.main.async { self.availabilitySink = nil }
        return nil
    }

    @MainActor private func publishAvailability(_ available: Bool) {
        guard !sleeping || !available else { return }
        if lastAvailability != nil || !available { MartenTunBridge.shared.invalidateRouteProof() }
        lastAvailability = available
        availabilitySink?(available)
    }

    private func observeNetwork() {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        let keys = [Self.ipv4Key, Self.ipv6Key] as CFArray
        let patterns = [Self.linkPattern, Self.interfaceAddressPattern, Self.serviceAddressPattern] as CFArray
        guard let store = SCDynamicStoreCreate(nil, "Marten network diagnostics" as CFString, { store, _, pointer in
            guard let pointer = pointer else { return }
            Unmanaged<MartenNetworkDiagnostics>.fromOpaque(pointer).takeUnretainedValue().recordNetwork(store)
        }, &context), SCDynamicStoreSetNotificationKeys(store, keys, patterns),
              SCDynamicStoreSetDispatchQueue(store, queue) else {
            Self.log.notice("event=network_observer_unavailable")
            return
        }
        self.store = store
        recordNetwork(store)
    }

    private func recordNetwork(_ store: SCDynamicStore, afterWake: Bool = false) {
        guard let values = SCDynamicStoreCopyMultiple(store, [Self.ipv4Key, Self.ipv6Key] as CFArray,
                                                      [Self.linkPattern, Self.interfaceAddressPattern, Self.serviceAddressPattern] as CFArray)
                as? [String: [String: Any]] else {
            if !snapshotUnavailable {
                Self.log.notice("event=network_snapshot_unavailable")
                snapshotUnavailable = true
                lastSnapshot = nil
            }
            if afterWake { DispatchQueue.main.async { self.publishAvailability(true) } }
            return
        }
        snapshotUnavailable = false
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        var kinds: [String: PrimaryInterface] = [:]
        var wifiLinks: [Link] = []
        for interface in interfaces {
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let type = SCNetworkInterfaceGetInterfaceType(interface) else { continue }
            if type == kSCNetworkInterfaceTypeIEEE80211 {
                kinds[name] = .wifi
                let active = values["State:/Network/Interface/\(name)/Link"]?[kSCPropNetLinkActive as String] as? Bool
                wifiLinks.append(active.map { $0 ? .up : .down } ?? .unknown)
            } else if type == kSCNetworkInterfaceTypeEthernet {
                kinds[name] = .ethernet
            }
        }

        func primary(_ key: String) -> PrimaryInterface {
            guard let name = values[key]?[kSCDynamicStorePropNetPrimaryInterface as String] as? String else { return .none }
            if name.hasPrefix("utun") { return .tunnel }
            return kinds[name] ?? .other
        }

        // Compare physical paths locally. Never publish interface names,
        // addresses or identifiers, or use this hint as route proof.
        func path(_ route: [String: Any], name: String, family: String) -> String? {
            guard !name.hasPrefix("utun"), name != "lo0",
                  values["State:/Network/Interface/\(name)/Link"]?[kSCPropNetLinkActive as String] as? Bool != false
            else { return nil }
            let addresses = (route["Addresses"] ?? values["State:/Network/Interface/\(name)/\(family)"]?["Addresses"])
                as? [String] ?? []
            let router = route["Router"] as? String ?? ""
            return ([name, router] + addresses.sorted()).joined(separator: "|")
        }
        let physicalPath = [Self.ipv4Key, Self.ipv6Key].flatMap { key -> [String] in
            let family = key.hasSuffix("IPv4") ? "IPv4" : "IPv6"
            if let route = values[key],
               let name = route[kSCDynamicStorePropNetPrimaryInterface as String] as? String,
               let primary = path(route, name: name, family: family) { return [primary] }
            // A VPN can be configd's primary interface while its underlay is
            // still reachable. Look for an active service with a gateway.
            return values.compactMap { serviceKey, route -> String? in
                guard serviceKey.hasPrefix("State:/Network/Service/"), serviceKey.hasSuffix("/\(family)"),
                      let name = route["InterfaceName"] as? String,
                      let router = route["Router"] as? String, !router.isEmpty else { return nil }
                return path(route, name: name, family: family)
            }.sorted()
        }
        if physicalPath != lastPhysicalPath || afterWake {
            lastPhysicalPath = physicalPath
            let available = !physicalPath.isEmpty
            DispatchQueue.main.async { self.publishAvailability(available) }
        }

        let wifi: Link
        if wifiLinks.isEmpty { wifi = interfaces.isEmpty ? .unknown : .absent }
        else if wifiLinks.contains(.up) { wifi = .up }
        else if wifiLinks.contains(.unknown) { wifi = .unknown }
        else { wifi = .down }
        let snapshot = Snapshot(wifi: wifi, ipv4: primary(Self.ipv4Key), ipv6: primary(Self.ipv6Key))
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        Self.log.notice("""
            event=network_state wifi_link=\(snapshot.wifi.rawValue, privacy: .public) \
            primary_ipv4=\(snapshot.ipv4.rawValue, privacy: .public) primary_ipv6=\(snapshot.ipv6.rawValue, privacy: .public)
            """)
    }
}
