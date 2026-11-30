import Foundation
@testable import Moblin
import Network
import Testing

// Harness for SrtlaReceiverInteropSuite. The real SrtlaClient sends over two Moblink style
// links. Each link goes through a fault injecting UDP proxy to an SRTLA receiver started from
// tests/srtla-receivers. The receiver forwards SRT to the sink below.

private let interopQueue = DispatchQueue(label: "com.eerimoq.srtla-interop")

struct SrtlaInteropReceiver: Sendable, CustomTestStringConvertible {
    let name: String
    let port: UInt16
    let sinkPort: UInt16

    var testDescription: String {
        name
    }

    static let all: [SrtlaInteropReceiver] = [
        .init(name: "BELABOX", port: 57101, sinkPort: 57201),
        .init(name: "irlserver", port: 57102, sinkPort: 57202),
        .init(name: "OpenIRL", port: 57103, sinkPort: 57203),
        .init(name: "CERALIVE", port: 57104, sinkPort: 57204),
    ]

    static let available: [SrtlaInteropReceiver] = probe(receivers: all)

    // A receiver is available when it answers a REG1 with a REG2 on its loopback port.
    private static func probe(receivers: [SrtlaInteropReceiver]) -> [SrtlaInteropReceiver] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            return []
        }
        defer {
            close(fd)
        }
        var timeout = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var request = createSrtlaPacket(type: .reg1, length: srtControlTypeSize + 256)
        request[srtControlTypeSize...] = Data.random(length: 256)
        for receiver in receivers {
            var address = loopbackAddress(port: receiver.port)
            _ = request.withUnsafeBytes { bytes in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes.baseAddress, bytes.count, 0, $0,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        var answered: Set<UInt16> = []
        let deadline = ContinuousClock.now + .milliseconds(500)
        var buffer = [UInt8](repeating: 0, count: 2048)
        while ContinuousClock.now < deadline, answered.count < receivers.count {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &length)
                }
            }
            if count >= 2, buffer[0] == 0x92, buffer[1] == 0x01 {
                answered.insert(UInt16(bigEndian: from.sin_port))
            }
        }
        return receivers.filter { answered.contains($0.port) }
    }

    private static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}

private let registrationTypes = SrtlaPacketType.reg1.rawValue ... SrtlaPacketType.regNak.rawValue

enum SrtlaInteropFault {
    // Forward everything.
    case pass
    // Forward only SRTLA registration packets, like the links in issue 631 that register
    // but carry nothing else.
    case registrationOnly
    // Drop the receiver's SRTLA ACKs to the sender, so the link registers but never
    // proves delivery.
    case dropSrtlaAcks
    // Drop everything.
    case blackhole

    func forwards(direction: SrtlaInteropEvent.Direction, type: UInt16?) -> Bool {
        switch self {
        case .pass:
            true
        case .registrationOnly:
            type.map { registrationTypes.contains($0) } ?? false
        case .dropSrtlaAcks:
            direction == .toReceiver || type != SrtlaPacketType.ack.rawValue
        case .blackhole:
            false
        }
    }
}

struct SrtlaInteropEvent {
    enum Direction {
        case toReceiver
        case toSender
    }

    let time: ContinuousClock.Instant
    let link: String
    // Increments for every new sender socket on the link, for example a replaced tunnel.
    let generation: Int
    let direction: Direction
    // SRTLA or SRT control type without the control bit, nil for SRT data.
    let type: UInt16?
    let sequence: UInt32?
    let forwarded: Bool
}

final class SrtlaInteropRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SrtlaInteropEvent] = []
    private var sent: [(time: ContinuousClock.Instant, sequence: UInt32)] = []
    private var received: [UInt32: ContinuousClock.Instant] = [:]
    private var restarts: [ContinuousClock.Instant] = []

    func append(_ event: SrtlaInteropEvent) {
        lock.withLock { events.append(event) }
    }

    func appendSent(sequence: UInt32) {
        lock.withLock { sent.append((.now, sequence)) }
    }

    func appendReceived(sequence: UInt32) {
        lock.withLock {
            if received[sequence] == nil {
                received[sequence] = .now
            }
        }
    }

    func appendRestart() {
        lock.withLock { restarts.append(.now) }
    }

    func hasRegistration(link: String) -> Bool {
        lock.withLock {
            events.contains {
                $0.link == link && $0.direction == .toSender && $0.forwarded
                    && $0.type == SrtlaPacketType.reg3.rawValue
            }
        }
    }

    var snapshot: SrtlaInteropSnapshot {
        lock.withLock {
            SrtlaInteropSnapshot(events: events, sent: sent, received: received, restarts: restarts)
        }
    }
}

struct SrtlaInteropSnapshot {
    let events: [SrtlaInteropEvent]
    let sent: [(time: ContinuousClock.Instant, sequence: UInt32)]
    let received: [UInt32: ContinuousClock.Instant]
    let restarts: [ContinuousClock.Instant]

    func data(link: String) -> [SrtlaInteropEvent] {
        events.filter { $0.link == link && $0.direction == .toReceiver && $0.sequence != nil }
    }

    func sequences(link: String) -> Set<UInt32> {
        Set(data(link: link).compactMap(\.sequence))
    }

    // Data on the link whose sequence the sender never sent on the other link. A copy always
    // repeats a sequence that also goes out on a delivering link.
    func originals(link: String, other: String) -> [SrtlaInteropEvent] {
        let otherSequences = sequences(link: other)
        return data(link: link).filter { !otherSequences.contains($0.sequence!) }
    }

    func registrations(link: String) -> [SrtlaInteropEvent] {
        events.filter {
            $0.link == link && $0.direction == .toSender && $0.forwarded
                && $0.type == SrtlaPacketType.reg3.rawValue
        }
    }

    func firstSrtlaAck(link: String) -> SrtlaInteropEvent? {
        events.first {
            $0.link == link && $0.direction == .toSender && $0.forwarded
                && $0.type == SrtlaPacketType.ack.rawValue
        }
    }

    // Sequences the source sent in the window that never reached the sink.
    func missing(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> (missing: Int, total: Int) {
        let window = sent.filter { $0.time >= start && $0.time <= end }
        return (window.filter { received[$0.sequence] == nil }.count, window.count)
    }
}

// Control packets can be as short as their two byte type, for example REG3 from BELABOX.
private func classify(packet: Data) -> (type: UInt16?, sequence: UInt32?) {
    guard packet.count >= 2 else {
        return (nil, nil)
    }
    if !isSrtDataPacket(packet: packet) {
        return (getSrtControlPacketType(packet: packet), nil)
    }
    guard packet.count >= 4 else {
        return (nil, nil)
    }
    return (nil, getSrtSequenceNumber(packet: packet))
}

private func receiveLoop(_ connection: NWConnection, handler: @escaping @Sendable (Data) -> Void) {
    connection.receiveMessage { [weak connection] data, _, _, error in
        if let data {
            handler(data)
        }
        if error == nil, let connection {
            receiveLoop(connection, handler: handler)
        }
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func resume(throwing error: Error? = nil) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        guard let continuation else {
            return
        }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }
}

private func startUdpListener(
    port: NWEndpoint.Port? = nil,
    newConnectionHandler: @escaping @Sendable (NWConnection) -> Void
) async throws -> NWListener {
    let parameters = NWParameters.udp
    let listener: NWListener
    if let port {
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port)
    } else {
        listener = try NWListener(using: parameters)
    }
    listener.newConnectionHandler = newConnectionHandler
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        let once = ResumeOnce(continuation)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                once.resume()
            case let .failed(error):
                once.resume(throwing: error)
            default:
                break
            }
        }
        listener.start(queue: interopQueue)
    }
    return listener
}

// One sender socket on a proxied link and its own upstream socket. Used on interopQueue only.
private final class SrtlaInteropProxySession: @unchecked Sendable {
    let sender: NWConnection
    let upstream: NWConnection
    private var pending: [Data] = []
    private var upstreamReady = false

    init(sender: NWConnection, upstream: NWConnection) {
        self.sender = sender
        self.upstream = upstream
    }

    func upstreamBecameReady() {
        upstreamReady = true
        for packet in pending {
            upstream.send(content: packet, completion: .idempotent)
        }
        pending.removeAll()
    }

    func sendUpstream(packet: Data) {
        if upstreamReady {
            upstream.send(content: packet, completion: .idempotent)
        } else {
            pending.append(packet)
        }
    }

    func cancel() {
        sender.cancel()
        upstream.cancel()
    }
}

// One proxied link. Every new sender socket gets its own upstream socket, so the receiver
// sees a replaced tunnel as a new link, as it would with a real Moblink relay.
final class SrtlaInteropLinkProxy: @unchecked Sendable {
    let name: String
    private let receiverPort: NWEndpoint.Port
    private let recorder: SrtlaInteropRecorder
    private let lock = NSLock()
    private var currentFault: SrtlaInteropFault
    private var listener: NWListener?
    private var sessions: [SrtlaInteropProxySession] = []
    private var generations = 0

    init(name: String, receiverPort: UInt16, fault: SrtlaInteropFault, recorder: SrtlaInteropRecorder) {
        self.name = name
        self.receiverPort = NWEndpoint.Port(integerLiteral: receiverPort)
        currentFault = fault
        self.recorder = recorder
    }

    var fault: SrtlaInteropFault {
        get { lock.withLock { currentFault } }
        set { lock.withLock { currentFault = newValue } }
    }

    var endpoint: NWEndpoint {
        .hostPort(host: "127.0.0.1", port: listener!.port!)
    }

    func start() async throws {
        listener = try await startUdpListener { [weak self] sender in
            self?.accept(sender: sender)
        }
    }

    func stop() {
        interopQueue.sync {
            listener?.cancel()
            for session in sessions {
                session.cancel()
            }
            sessions.removeAll()
        }
    }

    private func accept(sender: NWConnection) {
        generations += 1
        let generation = generations
        let upstream = NWConnection(host: "127.0.0.1", port: receiverPort, using: .udp)
        let session = SrtlaInteropProxySession(sender: sender, upstream: upstream)
        sessions.append(session)
        upstream.stateUpdateHandler = { state in
            if case .ready = state {
                session.upstreamBecameReady()
            }
        }
        upstream.start(queue: interopQueue)
        sender.start(queue: interopQueue)
        receiveLoop(sender) { [weak self] packet in
            guard let self, forward(packet: packet, direction: .toReceiver, generation: generation) else {
                return
            }
            session.sendUpstream(packet: packet)
        }
        receiveLoop(upstream) { [weak self] packet in
            guard let self, forward(packet: packet, direction: .toSender, generation: generation) else {
                return
            }
            session.sender.send(content: packet, completion: .idempotent)
        }
    }

    private func forward(packet: Data, direction: SrtlaInteropEvent.Direction, generation: Int) -> Bool {
        let (type, sequence) = classify(packet: packet)
        let forwarded = fault.forwards(direction: direction, type: type)
        recorder.append(SrtlaInteropEvent(
            time: .now,
            link: name,
            generation: generation,
            direction: direction,
            type: type,
            sequence: sequence,
            forwarded: forwarded
        ))
        return forwarded
    }
}

// Stands in for the SRT server behind the receiver. Records every data sequence and sends
// cumulative SRT ACKs back, which the receiver relays to all links.
final class SrtlaInteropSink: @unchecked Sendable {
    private let port: NWEndpoint.Port
    private let recorder: SrtlaInteropRecorder
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var received: Set<UInt32> = []
    private var nextExpected: UInt32?
    private var packetsSinceAck = 0

    init(port: UInt16, recorder: SrtlaInteropRecorder) {
        self.port = NWEndpoint.Port(integerLiteral: port)
        self.recorder = recorder
    }

    func start() async throws {
        listener = try await startUdpListener(port: port) { [weak self] connection in
            guard let self else {
                return
            }
            connections.append(connection)
            connection.start(queue: interopQueue)
            receiveLoop(connection) { [weak self, weak connection] packet in
                guard let self, let connection else {
                    return
                }
                handle(packet: packet, connection: connection)
            }
        }
    }

    func stop() {
        interopQueue.sync {
            listener?.cancel()
            for connection in connections {
                connection.cancel()
            }
            connections.removeAll()
        }
    }

    private func handle(packet: Data, connection: NWConnection) {
        guard packet.count >= 16, isSrtDataPacket(packet: packet) else {
            return
        }
        let sequence = getSrtSequenceNumber(packet: packet)
        recorder.appendReceived(sequence: sequence)
        received.insert(sequence)
        if nextExpected == nil {
            nextExpected = sequence
        }
        while let expected = nextExpected, received.contains(expected) {
            received.remove(expected)
            nextExpected = expected + 1
        }
        packetsSinceAck += 1
        if packetsSinceAck >= 10, let nextExpected {
            packetsSinceAck = 0
            var ack = Data(count: 20)
            ack.setUInt16Be(value: SrtPacketType.ack.rawValue | srtControlPacketTypeBit)
            ack.setUInt32Be(value: nextExpected, offset: 16)
            connection.send(content: ack, completion: .idempotent)
        }
    }
}

// Feeds the client SRT data packets at a constant rate, like the local SRT sender would.
final class SrtlaInteropSource: @unchecked Sendable {
    private let recorder: SrtlaInteropRecorder
    private var timer: DispatchSourceTimer?
    private var sequence: UInt32 = 1000

    init(recorder: SrtlaInteropRecorder) {
        self.recorder = recorder
    }

    func start(client: SrtlaClient, packetsPerSecond: Int) {
        srtlaClientQueue.sync {
            let timer = DispatchSource.makeTimerSource(queue: srtlaClientQueue)
            timer.schedule(deadline: .now(), repeating: .microseconds(1_000_000 / packetsPerSecond))
            timer.setEventHandler { [weak self, weak client] in
                guard let self, let client else {
                    return
                }
                sequence += 1
                recorder.appendSent(sequence: sequence)
                client.handleLocalPacket(packet: makeDataPacket(sequence: sequence))
            }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        srtlaClientQueue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func makeDataPacket(sequence: UInt32) -> Data {
        var packet = Data(count: 16 + 7 * MpegTsPacket.size)
        packet.setUInt32Be(value: sequence)
        packet.setUInt32Be(value: 0xC000_0000 | (sequence & 0x03FF_FFFF), offset: 4)
        packet.setUInt32Be(value: 0x1234_5678, offset: 12)
        for index in 0 ..< 7 {
            let offset = 16 + index * MpegTsPacket.size
            packet[offset] = 0x47
            packet[offset + 1] = 0x1F
            packet[offset + 2] = 0xFF
            packet[offset + 3] = 0x10
        }
        return packet
    }
}

// Owns the client, its two links and the sink for one test case.
final class SrtlaInteropRun: SrtlaDelegate, @unchecked Sendable {
    static let primary = "primary"
    static let secondary = "secondary"

    let receiver: SrtlaInteropReceiver
    let recorder = SrtlaInteropRecorder()
    let primaryProxy: SrtlaInteropLinkProxy
    let secondaryProxy: SrtlaInteropLinkProxy
    private let sink: SrtlaInteropSink
    private let source: SrtlaInteropSource
    private var decoy: NWListener?
    private var client: SrtlaClient?
    private let lock = NSLock()
    private var ready = false
    private var stopped = false
    private var errors: [String] = []
    private var relays: [UUID: (endpoint: NWEndpoint, name: String)] = [:]

    init(receiver: SrtlaInteropReceiver) {
        self.receiver = receiver
        primaryProxy = SrtlaInteropLinkProxy(
            name: Self.primary,
            receiverPort: receiver.port,
            fault: .pass,
            recorder: recorder
        )
        secondaryProxy = SrtlaInteropLinkProxy(
            name: Self.secondary,
            receiverPort: receiver.port,
            fault: .pass,
            recorder: recorder
        )
        sink = SrtlaInteropSink(port: receiver.sinkPort, recorder: recorder)
        source = SrtlaInteropSource(recorder: recorder)
    }

    var clientErrors: [String] {
        lock.withLock { errors }
    }

    // Registers the primary link and starts the media. The client's own destination is a
    // silent decoy, so links that it opens on the machine's interfaces never register.
    func start(packetsPerSecond: Int = 500) async throws {
        try await sink.start()
        try await primaryProxy.start()
        try await secondaryProxy.start()
        let decoy = try await startUdpListener { _ in }
        self.decoy = decoy
        let client = SrtlaClient(
            delegate: self,
            passThrough: false,
            mpegtsPacketsPerPacket: 7,
            packetPadding: false,
            networkInterfaceNames: [],
            connectionPriorities: SettingsStreamSrtConnectionPriorities(),
            srtImplementation: .moblin
        )
        self.client = client
        client.start(
            uri: "srtla://127.0.0.1:\(decoy.port!.rawValue)",
            timeout: 10,
            dnsLookupStrategy: .system
        )
        addRelay(proxy: primaryProxy)
        try await waitFor("the primary link to register") {
            self.lock.withLock { self.ready }
        }
        source.start(client: client, packetsPerSecond: packetsPerSecond)
    }

    func addSecondary(fault: SrtlaInteropFault) {
        secondaryProxy.fault = fault
        addRelay(proxy: secondaryProxy)
    }

    func stop() {
        guard !lock.withLock({ stopped }) else {
            return
        }
        lock.withLock { stopped = true }
        source.stop()
        client?.stop()
        srtlaClientQueue.sync {}
        client = nil
        primaryProxy.stop()
        secondaryProxy.stop()
        sink.stop()
        interopQueue.sync {
            decoy?.cancel()
        }
    }

    func waitFor(_ what: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                throw "Timed out waiting for \(what) with \(receiver.name)"
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func addRelay(proxy: SrtlaInteropLinkProxy) {
        let id = UUID()
        lock.withLock {
            relays[id] = (proxy.endpoint, proxy.name)
        }
        client?.addMoblink(endpoint: proxy.endpoint, id: id, name: proxy.name)
    }

    func srtlaReady(port _: UInt16) {
        lock.withLock { ready = true }
    }

    func srtlaError(message: String) {
        lock.withLock { errors.append(message) }
    }

    func srtlaReceivedPacket(packet _: Data) {}

    func moblinkStreamerDestinationAddress(address _: String, port _: UInt16) {}

    // Same order as the app: the old tunnel goes away, then the relay reports a new one.
    func moblinkStreamerRestartTunnel(relayId: UUID) {
        guard let relay = lock.withLock({ relays[relayId] }), let client else {
            return
        }
        recorder.appendRestart()
        client.removeMoblink(endpoint: relay.endpoint)
        srtlaClientQueue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak client] in
            client?.addMoblink(endpoint: relay.endpoint, id: relayId, name: relay.name)
        }
    }
}
