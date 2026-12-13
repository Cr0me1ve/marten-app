import Foundation
import Network

// A finite, cancellable host-network proof. This deliberately uses ordinary
// sockets rather than the core's outbound URL test or the system HTTP proxy.
final class MartenRouteProof {
    private enum Outcome: String {
        case verified, deadline, cancelled
    }

    private enum Progress: String {
        case connecting, writing, reading, verified
        case invalidResponse = "invalid_response"
        case networkUnreachable = "network_unreachable"
        case dnsError = "dns_error"
        case tlsError = "tls_error"
        case connectionRefused = "connection_refused"
        case connectionReset = "connection_reset"
        case timedOut = "timed_out"
        case ioError = "io_error"

        init(error: NWError) {
            switch error {
            case .dns: self = .dnsError
            case .tls: self = .tlsError
            case .posix(.ENETDOWN), .posix(.ENETUNREACH), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN):
                self = .networkUnreachable
            case .posix(.ECONNREFUSED): self = .connectionRefused
            case .posix(.ECONNRESET): self = .connectionReset
            case .posix(.ETIMEDOUT): self = .timedOut
            default: self = .ioError
            }
        }

        mutating func record(_ progress: Self) {
            if self != .verified { self = progress }
        }
    }

    private let queue = DispatchQueue(label: "app.marten.client.route-proof")
    let sequence: UInt64
    private var connections: [NWConnection] = []
    private var deadline: DispatchWorkItem?
    private var completion: ((Bool) -> Void)?
    private var startedAt: UInt64 = 0
    private var dnsProgress: Progress = .connecting
    private var httpsProgress: [Progress] = [.connecting, .connecting]

    init(sequence: UInt64) { self.sequence = sequence }

    func start(dns: String, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard self.completion == nil else { completion(false); return }
            self.completion = completion
            let now = DispatchTime.now()
            self.startedAt = now.uptimeNanoseconds
            let deadline = DispatchWorkItem { self.finish(.deadline) }
            self.deadline = deadline
            self.queue.asyncAfter(deadline: now + 8, execute: deadline)
            MartenNetworkDiagnostics.log.notice("event=route_proof_start check=\(self.sequence, privacy: .public)")
            self.checkDNS(dns)
            for (index, host) in ["www.gstatic.com", "cp.cloudflare.com"].enumerated() {
                self.checkHTTPS(host, index: index)
            }
        }
    }

    func cancel() { queue.async { self.finish(.cancelled) } }

    private func finish(_ outcome: Outcome) {
        guard let completion = completion else { return }
        self.completion = nil
        deadline?.cancel(); deadline = nil
        connections.forEach { $0.stateUpdateHandler = nil; $0.cancel() }; connections.removeAll()
        let duration = (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
        MartenNetworkDiagnostics.log.notice("""
            event=route_proof_end check=\(self.sequence, privacy: .public) outcome=\(outcome.rawValue, privacy: .public) \
            dns=\(self.dnsProgress.rawValue, privacy: .public) https_1=\(self.httpsProgress[0].rawValue, privacy: .public) \
            https_2=\(self.httpsProgress[1].rawValue, privacy: .public) duration_ms=\(duration, privacy: .public)
            """)
        completion(outcome == .verified)
    }

    private func admit() {
        if dnsProgress == .verified && httpsProgress.contains(.verified) { finish(.verified) }
    }

    private func checkDNS(_ address: String) {
        let id = UInt16.random(in: 1...UInt16.max)
        // Fresh A query for example.com; responses must echo the exact question.
        let question: [UInt8] = [7] + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 1, 0, 1]
        let query = Data([UInt8(id >> 8), UInt8(id & 255), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0] + question)
        let connection = NWConnection(host: NWEndpoint.Host(address), port: 53, using: .udp)
        connections.append(connection)
        connection.stateUpdateHandler = { state in
            guard self.completion != nil else { return }
            switch state {
            case .waiting(let error), .failed(let error):
                self.dnsProgress.record(Progress(error: error))
                return
            case .ready: self.dnsProgress.record(.writing)
            default: return
            }
            connection.send(content: query, completion: .contentProcessed { error in
                guard self.completion != nil else { return }
                if let error = error { self.dnsProgress.record(Progress(error: error)); return }
                self.dnsProgress.record(.reading)
                connection.receiveMessage { data, _, _, error in
                    guard self.completion != nil else { return }
                    if let error = error { self.dnsProgress.record(Progress(error: error)); return }
                    guard let data = data else { self.dnsProgress.record(.invalidResponse); return }
                    let bytes = Array(data)
                    guard bytes.count >= 12 + question.count,
                          bytes[0] == UInt8(id >> 8), bytes[1] == UInt8(id & 255),
                          bytes[2] & 0x80 != 0, bytes[2] & 0x02 == 0,
                          bytes[3] & 0x0f == 0, bytes[4] == 0, bytes[5] == 1,
                          bytes[6] != 0 || bytes[7] != 0,
                          Array(bytes[12..<(12 + question.count)]) == question else {
                        self.dnsProgress.record(.invalidResponse)
                        return
                    }
                    self.dnsProgress = .verified
                    self.admit()
                }
            })
        }
        connection.start(queue: queue)
    }

    private func checkHTTPS(_ host: String, index: Int) {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 443, using: .tls)
        connections.append(connection)
        connection.stateUpdateHandler = { state in
            guard self.completion != nil else { return }
            switch state {
            case .waiting(let error), .failed(let error):
                self.httpsProgress[index].record(Progress(error: error))
                return
            case .ready: self.httpsProgress[index].record(.writing)
            default: return
            }
            let request = Data("GET /generate_204 HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\nCache-Control: no-cache\r\n\r\n".utf8)
            connection.send(content: request, completion: .contentProcessed { error in
                guard self.completion != nil else { return }
                if let error = error { self.httpsProgress[index].record(Progress(error: error)); return }
                self.httpsProgress[index].record(.reading)
                self.receiveHTTPS(connection, index: index, bytes: Data())
            })
        }
        connection.start(queue: queue)
    }

    private func receiveHTTPS(_ connection: NWConnection, index: Int, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, complete, error in
            guard self.completion != nil else { return }
            if let error = error { self.httpsProgress[index].record(Progress(error: error)); return }
            var bytes = bytes
            if let data = data { bytes.append(data) }
            if let lineEnd = bytes.range(of: Data([13, 10])) {
                let line = String(decoding: bytes[..<lineEnd.lowerBound], as: UTF8.self)
                let fields = line.split(separator: " ")
                if fields.count >= 2, fields[0] == "HTTP/1.1" || fields[0] == "HTTP/1.0",
                   fields[1] == "204" || fields[1] == "200" {
                    self.httpsProgress[index] = .verified
                    self.admit()
                } else {
                    self.httpsProgress[index].record(.invalidResponse)
                }
            } else if !complete && bytes.count < 4096 {
                self.receiveHTTPS(connection, index: index, bytes: bytes)
            } else {
                self.httpsProgress[index].record(.invalidResponse)
            }
        }
    }
}
