import Foundation
import XCTest
@testable import NativeLite

final class XrayTCPProbeTests: XCTestCase {
    func testBatchKeepsTwelveSlotsAndRefillsAsSoonAsOneFrees() async {
        let nodes = makeNodes()
        let firstWave = expectation(description: "12 probes started")
        let nextProbe = expectation(description: "13th probe started")
        let gate = TCPProbeGate(firstWave: firstWave, nextProbe: nextProbe)
        let batch = Task {
            await XrayCoreService.measureTCPBatch(for: nodes) { _ in await gate.probe() }
        }

        await fulfillment(of: [firstWave], timeout: 3)
        await gate.releaseOne()
        await fulfillment(of: [nextProbe], timeout: 3)
        await gate.releaseAll()

        let results = await batch.value
        let peak = await gate.peak
        XCTAssertEqual(peak, 12)
        XCTAssertEqual(results, Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, 42) }))
    }

    func testCancelledBatchDoesNotStartQueuedNodesAndKeepsResultEntries() async {
        let nodes = makeNodes()
        let firstWave = expectation(description: "12 probes started before cancellation")
        let gate = TCPProbeGate(firstWave: firstWave)
        let batch = Task {
            await XrayCoreService.measureTCPBatch(for: nodes) { _ in await gate.probe() }
        }

        await fulfillment(of: [firstWave], timeout: 3)
        batch.cancel()
        await gate.releaseAll()

        let results = await batch.value
        let started = await gate.started
        XCTAssertEqual(started, 12)
        XCTAssertEqual(results, Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, -1) }))
    }

    private func makeNodes() -> [XrayNode] {
        (1...25).map { index in
            XrayNode(id: UUID(), name: "Node \(index)", rawLink: "", scheme: "vless", transport: "tcp",
                     security: "", host: "example.test", port: "443")
        }
    }
}

private actor TCPProbeGate {
    private let firstWave: XCTestExpectation
    private let nextProbe: XCTestExpectation?
    private var pending: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var started = 0
    private(set) var peak = 0

    init(firstWave: XCTestExpectation, nextProbe: XCTestExpectation? = nil) {
        self.firstWave = firstWave
        self.nextProbe = nextProbe
    }

    func probe() async -> Int {
        started += 1
        if !released {
            await withCheckedContinuation { continuation in
                pending.append(continuation)
                peak = max(peak, pending.count)
                if started == 12 { firstWave.fulfill() }
                if started == 13 { nextProbe?.fulfill() }
            }
        }
        return Task.isCancelled ? -1 : 42
    }

    func releaseOne() {
        if !pending.isEmpty { pending.removeFirst().resume() }
    }

    func releaseAll() {
        released = true
        let waiting = pending
        pending.removeAll()
        for continuation in waiting { continuation.resume() }
    }
}
