import Foundation
import SystemConfiguration

@_silgen_name("martenTunOpen")
func martenTunOpen(_ bytes: UnsafePointer<CChar>, _ length: Int32) -> Int32
@_silgen_name("martenTunClose")
func martenTunClose() -> Int32
@_silgen_name("martenTunRecoverLAN")
func martenTunRecoverLAN() -> Int32
@_silgen_name("martenTunSetTransportIdentity")
func martenTunSetTransportIdentity() -> Int32
@_silgen_name("martenTunProtectionState")
func martenTunProtectionState() -> Int32
@_silgen_name("martenTunArmProtection")
func martenTunArmProtection(_ uid: uid_t) -> Int32
@_silgen_name("martenTunReleaseProtection")
func martenTunReleaseProtection(_ uid: uid_t) -> Int32
@_silgen_name("martenTunPermitTraffic")
func martenTunPermitTraffic() -> Int32
@_silgen_name("martenTunTransportSocket")
func martenTunTransportSocket(_ family: Int32, _ type: Int32) -> Int32

// Only network-interface configuration runs with privileges. No profile files,
// user Keychain, proxy credentials, shell commands or core RPC server live here.
final class TunOwner {
    static let shared = TunOwner()
    let queue = DispatchQueue(label: "app.marten.client.tun-owner")
    var lease: String?
    var owner: uid_t?
    var connection: UUID?
    var orphaned = false
    var handle: FileHandle?
    var dnsStore: SCDynamicStore?
    var dnsKey: CFString?

    func configureDNS(_ settings: Data, lease: String) -> Bool {
        guard let config = try? JSONSerialization.jsonObject(with: settings) as? [String: Any],
              let addresses = config["inet4"] as? [String], let first = addresses.first,
              let host = first.split(separator: "/").first else { return false }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4, octets[3] < 255,
              let store = SCDynamicStoreCreateWithOptions(nil, martenTunService as CFString,
                [kSCDynamicStoreUseSessionKeys: true] as CFDictionary, nil, nil) else { return false }
        let key = "State:/Network/Service/\(martenTunService).\(lease)/DNS" as CFString
        let values: [String: Any] = [
            kSCPropNetDNSServerAddresses as String: ["\(octets[0]).\(octets[1]).\(octets[2]).\(octets[3] + 1)"],
            kSCPropNetDNSSupplementalMatchDomains as String: [""],
            kSCPropNetDNSSupplementalMatchOrders as String: [0]
        ]
        guard SCDynamicStoreSetValue(store, key, values as CFDictionary) else { return false }
        dnsStore = store; dnsKey = key
        return true
    }

    func close() -> Bool {
        let success = martenTunClose() == 0
        if success {
            try? handle?.close()
            handle = nil
            if let store = dnsStore, let key = dnsKey { SCDynamicStoreRemoveValue(store, key) }
            dnsStore = nil; dnsKey = nil
            lease = nil; owner = nil; connection = nil; orphaned = false
        }
        return success
    }
}

final class TunSession: NSObject, MartenTunHelperProtocol {
    let uid: uid_t
    let id = UUID()
    private var active = true // Accessed only on the owner's serial queue.
    init(uid: uid_t) { self.uid = uid }

    func status(withReply reply: @escaping (Int, String) -> Void) {
        reply(martenTunProtocolVersion, Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
    }

    func openTun(_ settings: Data, lease: String, withReply reply: @escaping (FileHandle?, String?) -> Void) {
        guard settings.count > 0, settings.count <= 32768, UUID(uuidString: lease) != nil else {
            reply(nil, "invalid_tun_request"); return
        }
        let owner = TunOwner.shared
        owner.queue.async {
            guard self.active, owner.lease == nil else { reply(nil, "tun_owner_busy"); return }
            guard martenTunArmProtection(self.uid) == 0 else { reply(nil, "tun_filter_setup_failed"); return }
            let fd = settings.withUnsafeBytes { bytes -> Int32 in
                guard let pointer = bytes.baseAddress else { return -1 }
                return martenTunOpen(pointer.assumingMemoryBound(to: CChar.self), Int32(settings.count))
            }
            guard fd >= 0 else { reply(nil, "tun_setup_failed"); return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            owner.lease = lease; owner.owner = self.uid; owner.connection = self.id
            owner.orphaned = false; owner.handle = handle
            guard owner.configureDNS(settings, lease: lease), martenTunPermitTraffic() == 0 else {
                _ = owner.close()
                reply(nil, "tun_network_setup_failed"); return
            }
            reply(handle, nil)
        }
    }

    func closeTun(_ lease: String, withReply reply: @escaping (Bool) -> Void) {
        let owner = TunOwner.shared
        owner.queue.async {
            guard owner.lease == lease else { reply(true); return }
            guard owner.owner == self.uid else { reply(false); return }
            reply(owner.close())
        }
    }

    func armProtection(withReply reply: @escaping (Bool) -> Void) {
        let owner = TunOwner.shared
        owner.queue.async {
            guard self.active, owner.lease == nil else { reply(false); return }
            reply(martenTunArmProtection(self.uid) == 0)
        }
    }

    func protectionState(withReply reply: @escaping (Int) -> Void) {
        TunOwner.shared.queue.async { reply(Int(martenTunProtectionState())) }
    }

    func releaseProtection(withReply reply: @escaping (Bool) -> Void) {
        let owner = TunOwner.shared
        owner.queue.async {
            guard self.active else { reply(false); return }
            if owner.lease != nil {
                guard owner.owner == self.uid, owner.orphaned, owner.close() else { reply(false); return }
            }
            reply(martenTunReleaseProtection(self.uid) == 0)
        }
    }

    func transportSocket(_ family: Int32, type: Int32, withReply reply: @escaping (FileHandle?) -> Void) {
        let owner = TunOwner.shared
        owner.queue.async {
            guard self.active, owner.owner == nil || owner.owner == self.uid else { reply(nil); return }
            let fd = martenTunTransportSocket(family, type)
            reply(fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        }
    }

    func reclaimOrphanedTun(withReply reply: @escaping (Bool) -> Void) {
        let owner = TunOwner.shared
        owner.queue.async {
            guard owner.lease != nil else { reply(true); return }
            guard owner.orphaned, owner.owner == self.uid else { reply(false); return }
            reply(owner.close())
        }
    }

    func disconnected() {
        let owner = TunOwner.shared
        owner.queue.async {
            self.active = false
            // Keep the route as a packet sink after GUI/core death. A fresh
            // authenticated connection from the same user may retire it before
            // starting a new VPN; no automatic direct-network fallback occurs.
            if owner.connection == self.id { owner.orphaned = true }
        }
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier > 0,
              connection.effectiveUserIdentifier != uid_t.max,
              let martenMainRequirement else { return false }
        connection.setCodeSigningRequirement(martenMainRequirement)
        let session = TunSession(uid: connection.effectiveUserIdentifier)
        connection.exportedInterface = NSXPCInterface(with: MartenTunHelperProtocol.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.disconnected() }
        connection.interruptionHandler = { session.disconnected() }
        connection.resume()
        return true
    }
}

// Installer sanity check: no listener, TUN, routes or DNS are created.
if CommandLine.arguments == [CommandLine.arguments[0], "--installation-check"] {
    print("Marten VPN helper protocol \(martenTunProtocolVersion) build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")")
    exit(0)
}

guard let martenMainRequirement else {
    NSLog("Marten VPN helper signing team unavailable")
    exit(1)
}
guard martenTunSetTransportIdentity() == 0 else {
    NSLog("Marten VPN transport identity unavailable")
    exit(1)
}
if martenTunRecoverLAN() != 0 { NSLog("Marten local network filter recovery failed") }
let delegate = ListenerDelegate()
let listener = NSXPCListener(machServiceName: martenTunService)
listener.setConnectionCodeSigningRequirement(martenMainRequirement)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
