import Cocoa
import FlutterMacOS
import SystemConfiguration
import Darwin

private typealias OpenTunFunction = @convention(c) (UnsafePointer<CChar>?, Int32, UnsafeMutablePointer<UInt64>?) -> Int32
private typealias CloseTunFunction = @convention(c) (UInt64) -> Int32
private typealias TransportSocketFunction = @convention(c) (Int32, Int32) -> Int32
private typealias PhysicalDNSFunction = @convention(c) (UnsafeMutablePointer<CChar>?, Int32) -> Int32
private typealias InstallTunFunction = @convention(c) (UInt, UInt) -> Void

@_cdecl("martenOpenSystemTun")
func martenOpenSystemTun(_ data: UnsafePointer<CChar>?, _ count: Int32, _ lease: UnsafeMutablePointer<UInt64>?) -> Int32 {
    guard let data = data, let lease = lease, count > 0, count <= 32768 else { return -1 }
    return MartenTunBridge.shared.open(Data(bytes: data, count: Int(count)), token: lease)
}

@_cdecl("martenCloseSystemTun")
func martenCloseSystemTun(_ lease: UInt64) -> Int32 {
    MartenTunBridge.shared.close(lease) ? 0 : -1
}

@_cdecl("martenDesktopTransportSocket")
func martenDesktopTransportSocket(_ family: Int32, _ type: Int32) -> Int32 {
    MartenTunBridge.shared.transportSocket(family, type: type)
}

@_cdecl("martenDesktopPhysicalDNS")
func martenDesktopPhysicalDNS(_ output: UnsafeMutablePointer<CChar>?, _ count: Int32) -> Int32 {
    guard let output, count > 0,
          let store = SCDynamicStoreCreate(nil, martenTunService as CFString, nil, nil) else { return -1 }
    var addresses: [String] = []
    for family in ["IPv4", "IPv6"] {
        guard let route = SCDynamicStoreCopyValue(store, "State:/Network/Global/\(family)" as CFString) as? [String: Any],
              let service = route[kSCDynamicStorePropNetPrimaryService as String] as? String,
              let name = route[kSCDynamicStorePropNetPrimaryInterface as String] as? String,
              !name.hasPrefix("utun"), name != "lo0", if_nametoindex(name) != 0 else { continue }
        let dynamic = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(service)/DNS" as CFString)
        let configured = SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(service)/DNS" as CFString)
        for settings in [dynamic, configured] {
            guard let dns = settings as? [String: Any],
                  let servers = dns[kSCPropNetDNSServerAddresses as String] as? [String] else { continue }
            for address in servers.prefix(8) {
                let entry = "\(address)\t\(name)"
                if !addresses.contains(entry) { addresses.append(entry) }
            }
        }
    }
    let bytes = Array(addresses.joined(separator: "\n").utf8)
    guard bytes.count <= count else { return -1 }
    bytes.withUnsafeBytes { source in
        if let start = source.baseAddress { _ = memcpy(output, start, bytes.count) }
    }
    return Int32(bytes.count)
}

final class MartenTunBridge {
    static let shared = MartenTunBridge()
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var leases: [UInt64: String] = [:]
    private var dnsAddresses: [UInt64: String] = [:]
    private var proof: MartenRouteProof?
    private var proofSequence: UInt64 = 0
    private var nextToken: UInt64 = 0
    private var library: UnsafeMutableRawPointer?
    private var transportPrepared = false

    func install() {
        guard let executable = Bundle.main.executableURL else { return }
        let path = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Frameworks/marten-core.dylib").path
        guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL),
              let symbol = dlsym(library, "martenSetTunBroker"),
              let transportSymbol = dlsym(library, "martenSetTransportBroker") else { return }
        self.library = library
        let install = unsafeBitCast(symbol, to: InstallTunFunction.self)
        let open: OpenTunFunction = martenOpenSystemTun
        let close: CloseTunFunction = martenCloseSystemTun
        install(unsafeBitCast(open, to: UInt.self), unsafeBitCast(close, to: UInt.self))
        let installTransport = unsafeBitCast(transportSymbol, to: InstallTunFunction.self)
        let transportSocket: TransportSocketFunction = martenDesktopTransportSocket
        let dns: PhysicalDNSFunction = martenDesktopPhysicalDNS
        installTransport(unsafeBitCast(transportSocket, to: UInt.self), unsafeBitCast(dns, to: UInt.self))
    }

    func prepare(language: String, result: @escaping FlutterResult) {
        let russian = language.hasPrefix("ru")
        func message(_ english: String, _ russianText: String) -> String { russian ? russianText : english }
        guard library != nil else {
            result(FlutterError(code: "vpn_helper_unavailable", message: message("The system VPN component is missing. Reinstall Marten.", "Системный компонент VPN отсутствует. Переустановите Marten."), details: nil)); return
        }
        guard #available(macOS 13.0, *) else {
            result(FlutterError(code: "vpn_helper_unavailable", message: message("System VPN requires macOS 13 or later", "Для системного VPN требуется macOS 13 или новее."), details: nil)); return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let compatibleHelper = self.checkInstalledVersion()
            let accepted = compatibleHelper && self.reclaimOrphaned() &&
                self.waitForReply({ (reply: @escaping (Bool) -> Void) in
                    guard let proxy = self.proxy(error: { reply(false) }) else { reply(false); return }
                    proxy.armProtection(withReply: reply)
                }, timeout: 10) == true
            if accepted {
                self.lock.lock(); self.transportPrepared = true; self.lock.unlock()
            }
            DispatchQueue.main.async {
                if accepted { result(nil) }
                else if !compatibleHelper {
                    result(FlutterError(code: "vpn_helper_unavailable", message: message("The VPN service is unavailable or outdated. Quit Marten and reinstall it using the latest PKG installer.", "Служба VPN недоступна или устарела. Закройте Marten и переустановите его из актуального PKG-установщика."), details: nil))
                } else {
                    result(FlutterError(code: "vpn_prepare_failed", message: message("Could not prepare the system VPN.", "Не удалось подготовить системный VPN."), details: nil))
                }
            }
        }
    }

    private func checkInstalledVersion() -> Bool {
        let expectedBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return waitForBool { reply in
            guard let proxy = self.proxy(error: { reply(false) }) else { reply(false); return }
            proxy.status { version, build in
                reply(version == martenTunProtocolVersion && build == expectedBuild)
            }
        }
    }

    func invalidateRouteProof() {
        lock.lock(); let proof = self.proof; self.proof = nil; lock.unlock()
        proof?.cancel()
    }

    func cleanup(result: @escaping FlutterResult) {
        invalidateRouteProof()
        DispatchQueue.global(qos: .userInitiated).async {
            self.lock.lock(); let tokens = Array(self.leases.keys); self.lock.unlock()
            let success = tokens.allSatisfy { self.close($0) }
            DispatchQueue.main.async { result(success) }
        }
    }

    private func proxy(error: @escaping () -> Void) -> MartenTunHelperProtocol? {
        lock.lock(); defer { lock.unlock() }
        if connection == nil {
            guard let martenHelperRequirement else { return nil }
            let connection = NSXPCConnection(machServiceName: martenTunService, options: .privileged)
            connection.setCodeSigningRequirement(martenHelperRequirement)
            connection.remoteObjectInterface = NSXPCInterface(with: MartenTunHelperProtocol.self)
            connection.invalidationHandler = { [weak self, weak connection] in
                guard let self = self else { return }
                self.lock.lock(); defer { self.lock.unlock() }
                if self.connection === connection { self.connection = nil }
            }
            connection.resume()
            self.connection = connection
        }
        return connection?.remoteObjectProxyWithErrorHandler { _ in error() } as? MartenTunHelperProtocol
    }

    private func reclaimOrphaned() -> Bool {
        lock.lock(); let ownsLiveTun = !leases.isEmpty; lock.unlock()
        if ownsLiveTun { return true }
        return waitForBool { reply in
            guard let proxy = self.proxy(error: { reply(false) }) else { reply(false); return }
            proxy.reclaimOrphanedTun(withReply: reply)
        }
    }

    private func waitForBool(_ operation: (@escaping (Bool) -> Void) -> Void) -> Bool {
        waitForReply(operation) == true
    }

    private func waitForReply<Value>(
        _ operation: (@escaping (Value) -> Void) -> Void,
        discard: @escaping (Value) -> Void = { _ in },
        timeout: TimeInterval? = 4
    ) -> Value? {
        let state = NSLock()
        let signal = DispatchSemaphore(value: 0)
        var outcome: Value?
        var finished = false
        operation { value in
            state.lock()
            if finished {
                state.unlock()
                discard(value)
                return
            }
            finished = true
            outcome = value
            state.unlock()
            signal.signal()
        }
        let arrived: Bool
        if let timeout {
            arrived = signal.wait(timeout: .now() + timeout) == .success
        } else {
            signal.wait()
            arrived = true
        }
        state.lock()
        finished = true
        let value = outcome
        state.unlock()
        if arrived { return value }
        if let value { discard(value) }
        return nil
    }

    func open(_ settings: Data, token: UnsafeMutablePointer<UInt64>) -> Int32 {
        guard let config = try? JSONSerialization.jsonObject(with: settings) as? [String: Any],
              let addresses = config["inet4"] as? [String], let first = addresses.first,
              let host = first.split(separator: "/").first else { return -1 }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4, octets[3] < 255 else { return -1 }
        let dns = "\(octets[0]).\(octets[1]).\(octets[2]).\(octets[3] + 1)"
        lock.lock(); let idle = leases.isEmpty; lock.unlock()
        guard idle else { return -1 }
        let request = UUID().uuidString
        let state = NSLock(); let signal = DispatchSemaphore(value: 0)
        var finished = false; var descriptor: Int32 = -1
        func fail() {
            state.lock(); defer { state.unlock() }
            guard !finished else { return }
            finished = true; signal.signal()
        }
        guard let proxy = proxy(error: fail) else { return -1 }
        proxy.openTun(settings, lease: request) { handle, _ in
            state.lock()
            if finished {
                state.unlock(); try? handle?.close()
                proxy.closeTun(request) { _ in }; return
            }
            if let handle = handle {
                descriptor = Darwin.fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 3)
                try? handle.close()
            }
            finished = true; state.unlock(); signal.signal()
        }
        if signal.wait(timeout: .now() + 10) != .success {
            state.lock(); finished = true; let lateDescriptor = descriptor; descriptor = -1; state.unlock()
            if lateDescriptor >= 0 { Darwin.close(lateDescriptor) }
            proxy.closeTun(request) { _ in }; return -1
        }
        state.lock(); let fd = descriptor; state.unlock()
        guard fd >= 0 else { proxy.closeTun(request) { _ in }; return -1 }
        lock.lock()
        guard nextToken < UInt64.max else {
            lock.unlock(); Darwin.close(fd); proxy.closeTun(request) { _ in }; return -1
        }
        nextToken += 1; token.pointee = nextToken; leases[nextToken] = request
        dnsAddresses[nextToken] = dns
        lock.unlock()
        return fd
    }

    func close(_ token: UInt64) -> Bool {
        lock.lock(); let lease = leases[token]; lock.unlock()
        guard let lease = lease else { return true }
        // This is the native close barrier, reached only on a worker. A
        // caller's UI deadline cannot make the helper relinquish a device it
        // still owns. Retry the same lease once if PF returned an error while
        // the OS was becoming responsive.
        func closeLease() -> Bool {
            waitForReply({ (reply: @escaping (Bool) -> Void) in
                guard let proxy = self.proxy(error: { reply(false) }) else { reply(false); return }
                proxy.closeTun(lease, withReply: reply)
            }, timeout: nil) == true
        }
        let success = closeLease() || closeLease()
        if success {
            lock.lock(); leases.removeValue(forKey: token); dnsAddresses.removeValue(forKey: token)
            let proof = self.proof; self.proof = nil; lock.unlock()
            proof?.cancel()
        }
        return success
    }

    func protectionState(result: @escaping FlutterResult) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard self.checkInstalledVersion() else { DispatchQueue.main.async { result(-1) }; return }
            let state = self.waitForReply {
                (reply: @escaping (Int) -> Void) in
                guard let proxy = self.proxy(error: { reply(-1) }) else { reply(-1); return }
                proxy.protectionState(withReply: reply)
            } ?? -1
            DispatchQueue.main.async { result(state) }
        }
    }

    func releaseProtection(result: @escaping FlutterResult) {
        DispatchQueue.global(qos: .userInitiated).async {
            self.lock.lock(); let hasTun = !self.leases.isEmpty; self.lock.unlock()
            let success = !hasTun && self.checkInstalledVersion() && self.waitForBool { reply in
                guard let proxy = self.proxy(error: { reply(false) }) else { reply(false); return }
                proxy.releaseProtection(withReply: reply)
            }
            if success {
                self.lock.lock(); self.transportPrepared = false; self.lock.unlock()
            }
            DispatchQueue.main.async { result(success) }
        }
    }

    func transportSocket(_ family: Int32, type: Int32) -> Int32 {
        lock.lock(); let prepared = transportPrepared; lock.unlock()
        guard prepared else { return -2 }
        return waitForReply({ (reply: @escaping (Int32) -> Void) in
            guard let proxy = self.proxy(error: { reply(-1) }) else { reply(-1); return }
            proxy.transportSocket(family, type: type) { handle in
                guard let handle else { reply(-1); return }
                defer { try? handle.close() }
                let fd = Darwin.fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 3)
                reply(fd)
            }
        }, discard: { fd in if fd >= 0 { Darwin.close(fd) } }) ?? -1
    }

    func verify(result: @escaping FlutterResult) {
        lock.lock()
        guard leases.count == 1, let token = leases.keys.first,
              let lease = leases[token], let dns = dnsAddresses[token], proof == nil else {
            let reason = proof == nil ? "tun_unavailable" : "check_in_progress"
            lock.unlock()
            MartenNetworkDiagnostics.log.notice("event=route_proof_skipped reason=\(reason, privacy: .public)")
            result(false)
            return
        }
        proofSequence &+= 1
        let sequence = proofSequence
        let proof = MartenRouteProof(sequence: sequence)
        self.proof = proof
        lock.unlock()
        proof.start(dns: dns) { [weak self, weak proof] success in
            DispatchQueue.main.async {
                guard let self else { result(false); return }
                self.lock.lock()
                let current = proof != nil && self.proof === proof
                let accepted = success && current && self.leases[token] == lease
                if current { self.proof = nil }
                self.lock.unlock()
                if success && !accepted {
                    MartenNetworkDiagnostics.log.notice("event=route_proof_rejected check=\(sequence, privacy: .public) reason=route_changed")
                }
                result(accepted)
            }
        }
    }
}
