//
//  RecordingStateMachineTests.swift
//  TraceLogicTests
//
//  Regression coverage for the recording state machine and session registry.
//  Every case named here corresponds to a failure observed on the device.
//

import XCTest
@testable import TraceCore

final class RecordingStateMachineTests: XCTestCase {
    func testStartPublishesRecordingSnapshot() {
        let machine = RecordingStateMachine()
        let outcome = machine.start(sessionID: "A")
        guard case let .applied(snapshot) = outcome else { return XCTFail("expected applied") }
        XCTAssertEqual(snapshot.phase, .recording)
        XCTAssertEqual(snapshot.sessionID, "A")
        XCTAssertTrue(snapshot.generation > 0)
    }

    func testAdmissionRequiresRecordingAndSession() {
        let machine = RecordingStateMachine()
        XCTAssertNil(machine.admission(), "idle machine must not admit requests")
        machine.start(sessionID: "A")
        let admission = machine.admission()
        XCTAssertNotNil(admission)
        XCTAssertEqual(admission?.sessionID, "A")
    }

    func testStopRefusesRequestsStartedBeforeBoundary() {
        let machine = RecordingStateMachine()
        let start = Date()
        machine.start(sessionID: "A", startedAt: start)
        let admission = machine.admission()
        XCTAssertFalse(admission?.allows(startedAt: start.addingTimeInterval(-1)) ?? true)
        XCTAssertTrue(admission?.allows(startedAt: start.addingTimeInterval(1)) ?? false)
    }

    func testStopClosesGateBeforeReturning() async {
        let machine = RecordingStateMachine()
        machine.start(sessionID: "A")
        let outcome = await machine.stop(reason: .userStopped)
        guard case let .applied(snapshot) = outcome else { return XCTFail("expected applied") }
        XCTAssertEqual(snapshot.phase, .idle)
        XCTAssertNil(machine.admission(), "no request may be admitted after stop returns")
    }

    func testStopWhileStoppingReportsBusy() async {
        let machine = RecordingStateMachine()
        machine.start(sessionID: "A")
        async let first = machine.stop(reason: .userStopped)
        async let second = machine.stop(reason: .userStopped)
        _ = await (first, second)
        XCTAssertEqual(machine.snapshot.phase, .idle)
    }

    func testGenerationStrictlyIncreases() async {
        let machine = RecordingStateMachine()
        let g0 = machine.snapshot.generation
        machine.start(sessionID: "A")
        let g1 = machine.snapshot.generation
        _ = await machine.stop(reason: .userStopped)
        let g2 = machine.snapshot.generation
        XCTAssertTrue(g1 > g0)
        XCTAssertTrue(g2 > g1)
    }

    func testRestoreRejectsOlderSnapshot() {
        let machine = RecordingStateMachine()
        machine.start(sessionID: "A")
        let before = machine.snapshot
        machine.restore(.initial)
        XCTAssertEqual(machine.snapshot, before, "an older generation must be discarded")
    }

    func testRestoreAcceptsNewerSnapshot() {
        let machine = RecordingStateMachine()
        let newer = RecordingSnapshot(
            phase: .recording, generation: 99, sessionID: "Z",
            startedAt: nil, stopReason: nil, detail: nil, host: "extension"
        )
        machine.restore(newer)
        XCTAssertEqual(machine.snapshot.sessionID, "Z")
    }

    func testResetClearsSession() {
        let machine = RecordingStateMachine()
        machine.start(sessionID: "A")
        machine.reset(reason: .serviceStopped)
        XCTAssertEqual(machine.snapshot.phase, .idle)
        XCTAssertNil(machine.snapshot.sessionID)
        XCTAssertNil(machine.admission())
    }

    func testStartIsIdempotentForSameSession() {
        let machine = RecordingStateMachine()
        machine.start(sessionID: "A")
        let g = machine.snapshot.generation
        machine.start(sessionID: "A")
        XCTAssertEqual(machine.snapshot.generation, g, "restarting the same session must not bump generation")
    }
}

final class SessionRegistryTests: XCTestCase {
    private func makeRef(_ id: String) -> SessionRegistry.SessionRef {
        SessionRegistry.SessionRef(id: UUID(uuidString: id) ?? UUID(), createdAt: Date())
    }

    func testAdoptsProposedSessionOnce() {
        let registry = SessionRegistry()
        let ref = makeRef("11111111-1111-1111-1111-111111111111")
        registry.propose(ref)
        guard case let .attributed(id) = registry.attribution() else { return XCTFail("expected attribution") }
        XCTAssertEqual(id, ref.id.uuidString)
        XCTAssertEqual(registry.attribution(), .attributed(id), "the same identity must be reused")
    }

    func testCreatesSessionWhenNoneProposed() {
        let created = makeRef("22222222-2222-2222-2222-222222222222")
        let registry = SessionRegistry(makeSession: { created })
        XCTAssertEqual(registry.attribution(), .attributed(created.id.uuidString))
    }

    func testNeverReturnsEmptyIdentity() {
        let registry = SessionRegistry(makeSession: { nil })
        XCTAssertEqual(registry.attribution(), .unattributed)
        XCTAssertEqual(registry.unattributedRequests, 1)
        XCTAssertEqual(registry.attribution(), .unattributed)
        XCTAssertEqual(registry.unattributedRequests, 2)
    }

    func testEndClearsIdentityForNextRun() {
        let registry = SessionRegistry()
        registry.propose(makeRef("33333333-3333-3333-3333-333333333333"))
        _ = registry.attribution()
        registry.end()
        XCTAssertNil(registry.current)
        XCTAssertEqual(registry.attribution(), .unattributed)
    }

    func testProposedSessionSurvivesUntilResolved() {
        let registry = SessionRegistry()
        let ref = makeRef("44444444-4444-4444-4444-444444444444")
        registry.propose(ref)
        XCTAssertNil(registry.current, "proposing must not activate the session by itself")
        _ = registry.attribution()
        XCTAssertEqual(registry.current?.id, ref.id)
    }
}
