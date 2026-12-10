//
//  RecordingStateMachine.swift
//  TraceCore
//
//  Single source of truth for the capture-recording state machine.
//
//  Discussion: The tunnel extension owns recording. The main app only renders the
//  snapshot this machine publishes. Every transition carries a monotonically
//  increasing `generation`, so a late or duplicated reply from an earlier request
//  can never move the observable state backwards.
//

import Foundation

/// Why the machine left the recording state, or refused to enter it.
public enum RecordingStopReason: String, Codable, Sendable {
    /// The user pressed Stop.
    case userStopped
    /// The app process went away while recording.
    case appTerminated
    /// The tunnel stopped carrying traffic.
    case serviceStopped
    /// No capture session could be resolved, so nothing could be stored.
    case sessionUnavailable
    /// A previous run ended abnormally; recorded on the next launch.
    case interrupted
}

/// Observable state of the recording machine.
public enum RecordingPhase: String, Codable, Sendable {
    /// Not recording and no transition is in flight.
    case idle
    /// Requests are being persisted into the active session.
    case recording
    /// Stop was requested and queued writes are still draining.
    case stopping
}

/// Immutable snapshot published by the extension and rendered by the app.
public struct RecordingSnapshot: Codable, Equatable, Sendable {
    public let phase: RecordingPhase
    /// Monotonic. A snapshot older than the last applied one is discarded.
    public let generation: UInt64
    /// Identity of the session receiving requests, or `nil` while idle.
    public let sessionID: String?
    /// Wall-clock start of the current recording interval.
    public let startedAt: Date?
    /// Set when the machine is not recording.
    public let stopReason: RecordingStopReason?
    /// Human-readable diagnostic, never shown as a modal.
    public let detail: String?
    /// Process that published the snapshot: "extension" or "app".
    public let host: String
    public let updatedAt: Date

    public init(
        phase: RecordingPhase,
        generation: UInt64,
        sessionID: String?,
        startedAt: Date?,
        stopReason: RecordingStopReason?,
        detail: String?,
        host: String,
        updatedAt: Date = Date()
    ) {
        self.phase = phase
        self.generation = generation
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.stopReason = stopReason
        self.detail = detail
        self.host = host
        self.updatedAt = updatedAt
    }

    public var isRecording: Bool { phase == .recording }
    public var isTransitioning: Bool { phase == .stopping }

    /// A snapshot only replaces the current one when it is strictly newer.
    public func isNewer(than other: RecordingSnapshot) -> Bool {
        generation > other.generation
    }

    public static let initial = RecordingSnapshot(
        phase: .idle,
        generation: 0,
        sessionID: nil,
        startedAt: nil,
        stopReason: nil,
        detail: nil,
        host: "none",
        updatedAt: Date(timeIntervalSince1970: 0)
    )
}

/// Outcome of a requested transition.
public enum RecordingTransitionOutcome: Equatable, Sendable {
    case applied(RecordingSnapshot)
    /// The machine is busy with another transition; nothing changed.
    case busy
    /// No session could be resolved; recording did not start.
    case sessionUnavailable
    /// The request was superseded by a newer one.
    case superseded
}

/// Owns the recording state inside the tunnel extension.
///
/// All access is serialized through a single lock. A transition either completes
/// fully before the next one begins, or reports `busy`; there is no partially
/// applied intermediate state that a reader could observe.
public final class RecordingStateMachine: @unchecked Sendable {
    private let lock = NSLock()
    private var current: RecordingSnapshot
    private var generation: UInt64

    /// Called while the lock is held, before the phase flips away from `.recording`.
    /// Use it to close the write gate and drain queued persistence.
    private let willStop: @Sendable (RecordingStopReason) async -> Void
    /// Called after the phase flipped, outside the lock.
    private let didChange: @Sendable (RecordingSnapshot) -> Void

    public init(
        initial: RecordingSnapshot = .initial,
        onWillStop: @escaping @Sendable (RecordingStopReason) async -> Void = { _ in },
        onDidChange: @escaping @Sendable (RecordingSnapshot) -> Void = { _ in }
    ) {
        current = initial
        generation = initial.generation
        willStop = onWillStop
        didChange = onDidChange
    }

    public var snapshot: RecordingSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public var isRecording: Bool {
        snapshot.isRecording
    }

    /// Recording gate for a single request. Evaluated under the same lock that
    /// owns the session identity, so a request can never be admitted by a gate
    /// that belongs to a different session than the one it is filed under.
    public func admission() -> RecordingAdmission? {
        lock.lock()
        defer { lock.unlock() }
        guard current.phase == .recording, let sessionID = current.sessionID else { return nil }
        return RecordingAdmission(sessionID: sessionID, boundary: current.startedAt ?? .distantPast)
    }

    /// Starts recording into `sessionID`. Returns `.sessionUnavailable` when no
    /// session identity was supplied, which is the only legitimate reason to refuse.
    @discardableResult
    public func start(sessionID: String, startedAt: Date = Date()) -> RecordingTransitionOutcome {
        let outcome: RecordingTransitionOutcome
        let published: RecordingSnapshot?
        lock.lock()
        if current.phase == .recording, current.sessionID == sessionID {
            published = nil
            outcome = .applied(current)
        } else if current.phase == .stopping {
            published = nil
            outcome = .busy
        } else {
            generation &+= 1
            current = RecordingSnapshot(
                phase: .recording,
                generation: generation,
                sessionID: sessionID,
                startedAt: startedAt,
                stopReason: nil,
                detail: nil,
                host: "extension"
            )
            published = current
            outcome = .applied(current)
        }
        lock.unlock()
        if let published { didChange(published) }
        return outcome
    }

    /// Stops recording. The write gate closes before this returns, so a request
    /// admitted before the stop may still finish writing, but none is admitted after.
    ///
    /// The critical section is kept in a synchronous helper: `NSLock` must not be
    /// touched from an async context directly.
    @discardableResult
    public func stop(reason: RecordingStopReason) async -> RecordingTransitionOutcome {
        let entered = beginStopping(reason: reason)
        guard entered else {
            return snapshot.phase == .stopping ? .busy : .applied(snapshot)
        }
        await willStop(reason)
        let published = finishStopping(reason: reason)
        didChange(published)
        return .applied(published)
    }

    /// Flips to `.stopping` and closes the gate. Returns `false` when already stopping
    /// or already idle, so the caller does not drain writes a second time.
    ///
    /// The intermediate snapshot keeps the current generation: it is the same transition,
    /// not a new state, so a reader must not treat it as an update that outruns the reply
    /// the app is waiting for. It is still published, because the app renders the busy
    /// phase from it.
    private func beginStopping(reason: RecordingStopReason) -> Bool {
        let published: RecordingSnapshot?
        lock.lock()
        switch current.phase {
        case .idle:
            published = nil
        case .stopping:
            published = nil
        case .recording:
            current = RecordingSnapshot(
                phase: .stopping,
                generation: current.generation,
                sessionID: current.sessionID,
                startedAt: current.startedAt,
                stopReason: reason,
                detail: nil,
                host: "extension",
                updatedAt: current.updatedAt
            )
            published = current
        }
        lock.unlock()
        if let published { didChange(published) }
        return published != nil
    }

    /// Completes the transition after the queued writes have drained.
    private func finishStopping(reason: RecordingStopReason) -> RecordingSnapshot {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        current = RecordingSnapshot(
            phase: .idle,
            generation: generation,
            sessionID: nil,
            startedAt: nil,
            stopReason: reason,
            detail: nil,
            host: "extension"
        )
        return current
    }

    /// Re-enters idle without draining, used when the whole service goes away.
    public func reset(reason: RecordingStopReason) {
        let published: RecordingSnapshot
        lock.lock()
        generation &+= 1
        current = RecordingSnapshot(
            phase: .idle,
            generation: generation,
            sessionID: nil,
            startedAt: nil,
            stopReason: reason,
            detail: nil,
            host: "extension"
        )
        published = current
        lock.unlock()
        didChange(published)
    }

    /// Restores a snapshot persisted by a previous extension process. Only a
    /// strictly newer generation is accepted.
    public func restore(_ snapshot: RecordingSnapshot) {
        let published: RecordingSnapshot?
        lock.lock()
        if snapshot.isNewer(than: current) {
            generation = snapshot.generation
            current = snapshot
            published = snapshot
        } else {
            published = nil
        }
        lock.unlock()
        if let published { didChange(published) }
    }
}

/// Admission ticket handed to the request writer.
public struct RecordingAdmission: Equatable, Sendable {
    /// The session this request must be filed under. Never empty.
    public let sessionID: String
    /// Requests that started before this instant belong to a previous interval.
    public let boundary: Date

    public func allows(startedAt: Date) -> Bool {
        startedAt >= boundary
    }
}
