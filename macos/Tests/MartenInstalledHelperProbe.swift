import Foundation
import Darwin

private final class ProbeReplyState: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var completed = false
    private var storedResponse: (protocolVersion: Int, build: String)?

    func finish(_ response: (protocolVersion: Int, build: String)?) {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return }
        completed = true
        storedResponse = response
        signal.signal()
    }

    func waitForResponse() -> Bool {
        signal.wait(timeout: .now() + 4) == .success
    }

    func response() -> (protocolVersion: Int, build: String)? {
        lock.lock()
        defer { lock.unlock() }
        return storedResponse
    }
}

@main
struct MartenInstalledHelperProbe {
    static func main() {
        guard CommandLine.arguments.count == 2 else {
            print("helper_status=invalid-expected-build")
            Darwin.exit(1)
        }
        let expectedBuild = CommandLine.arguments[1]
        guard !expectedBuild.isEmpty, expectedBuild.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            print("helper_status=invalid-expected-build")
            Darwin.exit(1)
        }
        guard #available(macOS 13.0, *) else {
            print("helper_status=unavailable")
            Darwin.exit(1)
        }
        guard let martenHelperRequirement = martenHelperRequirement else {
            print("helper_status=unavailable")
            Darwin.exit(1)
        }

        let connection = NSXPCConnection(machServiceName: martenTunService, options: .privileged)
        connection.setCodeSigningRequirement(martenHelperRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: MartenTunHelperProtocol.self)

        let reply = ProbeReplyState()

        connection.invalidationHandler = { reply.finish(nil) }
        connection.interruptionHandler = { reply.finish(nil) }
        connection.resume()

        guard let helper = connection.remoteObjectProxyWithErrorHandler({ _ in reply.finish(nil) })
            as? MartenTunHelperProtocol else {
            connection.invalidate()
            print("helper_status=unavailable")
            Darwin.exit(1)
        }
        helper.status { protocolVersion, build in
            reply.finish((protocolVersion, build))
        }

        guard reply.waitForResponse() else {
            connection.invalidate()
            print("helper_status=unavailable")
            Darwin.exit(1)
        }
        let installed = reply.response()
        connection.invalidate()

        guard let installed = installed else {
            print("helper_status=unavailable")
            Darwin.exit(1)
        }
        guard installed.protocolVersion == martenTunProtocolVersion,
              installed.build == expectedBuild else {
            print("helper_status=mismatch")
            Darwin.exit(1)
        }
        print("helper_status=ok protocol=\(martenTunProtocolVersion) build=\(expectedBuild)")
        Darwin.exit(0)
    }
}
