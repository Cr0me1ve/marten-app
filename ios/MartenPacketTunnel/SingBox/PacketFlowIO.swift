import Darwin
import Foundation
import MartenCore
import NetworkExtension

enum PacketFlowError: Error {
    case requiresPacketFlow
    case alreadyOpen
    case closed
    case invalidPacket
    case writeFailed
}

// Keep exactly one outstanding Apple read, even when the core is restarted
// within the same provider. A completion belongs to the lease that armed it.
final class PacketFlowIO {
    private let flow: NEPacketTunnelFlow
    private let condition = NSCondition()
    private let writeLock = NSLock()
    private var generation: UInt64 = 0
    private var activeGeneration: UInt64?
    private var readPending = false
    private var batch: [Data] = []
    private var nextPacket = 0

    init(_ flow: NEPacketTunnelFlow) {
        self.flow = flow
    }

    func open() throws -> PacketFlowLease {
        condition.lock()
        defer { condition.unlock() }
        guard activeGeneration == nil else { throw PacketFlowError.alreadyOpen }
        generation += 1
        activeGeneration = generation
        return PacketFlowLease(self, generation: generation)
    }

    fileprivate func readPacket(generation: UInt64) throws -> Data {
        condition.lock()
        defer { condition.unlock() }
        while activeGeneration == generation {
            if nextPacket < batch.count {
                let packet = batch[nextPacket]
                nextPacket += 1
                if nextPacket == batch.count {
                    batch = []
                    nextPacket = 0
                }
                return packet
            }
            if readPending {
                condition.wait()
                continue
            }
            readPending = true
            condition.unlock()
            flow.readPackets { [weak self] packets, _ in
                self?.receive(packets, generation: generation)
            }
            condition.lock()
        }
        throw PacketFlowError.closed
    }

    private func receive(_ packets: [Data], generation: UInt64) {
        condition.lock()
        defer { condition.unlock() }
        readPending = false
        if activeGeneration == generation {
            batch = packets
        }
        condition.broadcast()
    }

    fileprivate func writePacket(_ packet: Data, generation: UInt64) throws {
        let family: Int32
        switch packet.first.map({ $0 >> 4 }) {
        case 4: family = AF_INET
        case 6: family = AF_INET6
        default: throw PacketFlowError.invalidPacket
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        condition.lock()
        let isActive = activeGeneration == generation
        condition.unlock()
        guard isActive else { throw PacketFlowError.closed }
        guard flow.writePackets([packet], withProtocols: [NSNumber(value: family)]) else {
            throw PacketFlowError.writeFailed
        }
    }

    fileprivate func close(generation: UInt64) {
        writeLock.lock()
        defer { writeLock.unlock() }
        condition.lock()
        defer { condition.unlock() }
        guard activeGeneration == generation else { return }
        activeGeneration = nil
        batch = []
        nextPacket = 0
        condition.broadcast()
    }
}

final class PacketFlowLease: NSObject, LibboxPacketTunnelFlowProtocol {
    private let owner: PacketFlowIO
    private let generation: UInt64

    fileprivate init(_ owner: PacketFlowIO, generation: UInt64) {
        self.owner = owner
        self.generation = generation
    }

    deinit {
        owner.close(generation: generation)
    }

    func readPacket() throws -> Data {
        try owner.readPacket(generation: generation)
    }

    func writePacket(_ packet: Data?) throws {
        guard let packet else { throw PacketFlowError.invalidPacket }
        try owner.writePacket(packet, generation: generation)
    }

    func close() {
        owner.close(generation: generation)
    }
}
