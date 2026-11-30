import Foundation
@testable import Moblin
import Testing

// System tests for SRTLA link probation against real receivers. Start the receivers with
// `docker compose -f tests/srtla-receivers/compose.yml up -d --build` first. Without them,
// the suite is skipped.
@Suite(.serialized, .enabled(if: !SrtlaInteropReceiver.available.isEmpty))
struct SrtlaReceiverInteropSuite {
    private let primary = SrtlaInteropRun.primary
    private let secondary = SrtlaInteropRun.secondary

    @Test(arguments: SrtlaInteropReceiver.available)
    func freshLinkCarriesOnlyCopiesUntilAcknowledged(receiver: SrtlaInteropReceiver) async throws {
        let run = SrtlaInteropRun(receiver: receiver)
        defer {
            run.stop()
        }
        try await run.start()
        try await Task.sleep(for: .seconds(1))
        run.addSecondary(fault: .pass)
        try await Task.sleep(for: .seconds(4))
        run.stop()
        let snapshot = run.recorder.snapshot
        let registered = try #require(snapshot.registrations(link: secondary).first)
        let acknowledged = try #require(snapshot.firstSrtlaAck(link: secondary))
        let primarySequences = snapshot.sequences(link: primary)
        let beforeAck = snapshot.data(link: secondary).filter { $0.time < acknowledged.time }
        let originals = snapshot.originals(link: secondary, other: primary)
        report(receiver, "first SRTLA ACK \(milliseconds(registered.time, acknowledged.time)) ms after REG3, "
            + "\(beforeAck.count) packets before it, \(originals.count) originals after it")
        #expect(!beforeAck.isEmpty)
        #expect(beforeAck.compactMap(\.sequence).allSatisfy { primarySequences.contains($0) })
        #expect(originals.count > 100)
        let firstSent = try #require(snapshot.sent.first)
        expectNoLoss(snapshot, receiver, from: firstSent.time + .milliseconds(500))
        #expect(run.clientErrors.isEmpty)
    }

    // Issue 631: the link registers, but nothing else gets through in either direction.
    @Test(arguments: SrtlaInteropReceiver.available)
    func linkThatRegistersButDropsMediaNeverTakesOriginals(receiver: SrtlaInteropReceiver) async throws {
        let run = SrtlaInteropRun(receiver: receiver)
        defer {
            run.stop()
        }
        try await run.start()
        try await Task.sleep(for: .seconds(1))
        let added = ContinuousClock.now
        run.addSecondary(fault: .registrationOnly)
        try await Task.sleep(for: .seconds(30))
        run.stop()
        let snapshot = run.recorder.snapshot
        // Registered at once, again after the first receive timeout, and then only after a
        // 10 second retry delay. Without the delay it re-registers about every 6 seconds.
        let registrations = snapshot.registrations(link: secondary).map(\.time)
        let originals = snapshot.originals(link: secondary, other: primary)
        report(receiver, "registrations at \(registrations.map { milliseconds(added, $0) }) ms, "
            + "\(originals.count) originals on the failing link")
        #expect(originals.isEmpty)
        #expect((2 ... 3).contains(registrations.count))
        if registrations.count == 3 {
            #expect(registrations[1].duration(to: registrations[2]) > .seconds(14))
        }
        expectNoLoss(snapshot, receiver, from: added)
        #expect(run.clientErrors.isEmpty)
    }

    @Test(arguments: SrtlaInteropReceiver.available)
    func freshLinkTakesOverWhenThePrimaryDiesAfterItRegisters(receiver: SrtlaInteropReceiver) async throws {
        let run = SrtlaInteropRun(receiver: receiver)
        defer {
            run.stop()
        }
        try await run.start()
        try await Task.sleep(for: .seconds(1))
        run.addSecondary(fault: .pass)
        try await run.waitFor("the secondary link to register") {
            run.recorder.hasRegistration(link: secondary)
        }
        let cut = ContinuousClock.now
        run.primaryProxy.fault = .blackhole
        try await Task.sleep(for: .seconds(5))
        run.stop()
        let snapshot = run.recorder.snapshot
        let takeover = try #require(snapshot.originals(link: secondary, other: primary).first)
        report(receiver, "first original on the fresh link \(milliseconds(cut, takeover.time)) ms after cut")
        #expect(cut.duration(to: takeover.time) < .seconds(2))
        expectNoLoss(snapshot, receiver, from: cut + .seconds(2))
    }

    // The secondary registers and gets media through, but its SRTLA ACKs never arrive. When
    // the primary dies, the secondary only takes originals once the primary has timed out.
    @Test(arguments: SrtlaInteropReceiver.available)
    func unprovenLinkTakesOverOnceNoLinkIsDelivering(receiver: SrtlaInteropReceiver) async throws {
        let run = SrtlaInteropRun(receiver: receiver)
        defer {
            run.stop()
        }
        try await run.start()
        try await Task.sleep(for: .seconds(1))
        run.addSecondary(fault: .dropSrtlaAcks)
        try await run.waitFor("the secondary link to register") {
            run.recorder.hasRegistration(link: secondary)
        }
        try await Task.sleep(for: .seconds(1))
        let cut = ContinuousClock.now
        run.primaryProxy.fault = .blackhole
        try await Task.sleep(for: .seconds(9))
        run.stop()
        let snapshot = run.recorder.snapshot
        let takeover = try #require(snapshot.originals(link: secondary, other: primary).first)
        let delay = milliseconds(cut, takeover.time)
        let lastSent = try #require(snapshot.sent.last)
        let (missing, total) = snapshot.missing(from: cut, to: lastSent.time - .milliseconds(500))
        report(receiver, "first original on the unproven link \(delay) ms after cut, \(missing) of \(total) "
            + "packets missing from the cut on")
        #expect(cut.duration(to: takeover.time) < .seconds(7))
        expectNoLoss(snapshot, receiver, from: takeover.time + .milliseconds(500))
    }

    private func expectNoLoss(
        _ snapshot: SrtlaInteropSnapshot,
        _ receiver: SrtlaInteropReceiver,
        from start: ContinuousClock.Instant,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let end = snapshot.sent.last!.time - .milliseconds(500)
        let (missing, total) = snapshot.missing(from: start, to: end)
        report(receiver, "\(missing) of \(total) packets missing at the sink")
        #expect(total > 0, sourceLocation: sourceLocation)
        #expect(missing * 100 <= total, "\(missing) of \(total) missing", sourceLocation: sourceLocation)
    }

    private func report(_ receiver: SrtlaInteropReceiver, _ message: String, function: String = #function) {
        print("srtla-interop: \(receiver.name): \(function.prefix { $0 != "(" }): \(message)")
    }

    private func milliseconds(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: end).components
        return Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000)
    }
}
