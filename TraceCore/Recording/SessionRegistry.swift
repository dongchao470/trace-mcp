//
//  SessionRegistry.swift
//  TraceCore
//
//  Assigns every stored request to exactly one capture session.
//
//  Discussion: The historical bug this module exists to prevent is a request row
//  whose `session_id` is empty. Such a row is captured on disk but invisible in the
//  UI, because the home list only shows the current session. The registry therefore
//  refuses to hand out an empty identity: a writer either receives a real session ID
//  or an explicit `.unattributed` verdict that is counted, never silently stored.
//

import Foundation

/// How a stored request is attributed.
public enum SessionAttribution: Equatable, Sendable {
    /// Filed under this session.
    case attributed(String)
    /// No session could be resolved. The caller must not persist the row.
    case unattributed
}

/// Resolves the session a request belongs to.
///
/// The tunnel extension owns the authoritative identity. The app may propose a
/// session (it creates one right before starting the tunnel); the registry adopts
/// it once and keeps it for the whole run of the tunnel.
public final class SessionRegistry: @unchecked Sendable {
    public struct SessionRef: Equatable, Sendable {
        public let id: UUID
        public let createdAt: Date

        public init(id: UUID, createdAt: Date) {
            self.id = id
            self.createdAt = createdAt
        }
    }

    private let lock = NSLock()
    private var active: SessionRef?
    private var proposed: SessionRef?
    private var unattributedCount = 0

    /// Called when the registry needs a session and none was proposed.
    private let makeSession: @Sendable () -> SessionRef?

    public init(makeSession: @escaping @Sendable () -> SessionRef? = { nil }) {
        self.makeSession = makeSession
    }

    /// The app announces the session it created for the run that is about to start.
    public func propose(_ ref: SessionRef) {
        lock.lock()
        proposed = ref
        lock.unlock()
    }

    /// Resolves the active session, creating one when allowed.
    /// Returns `nil` only when no session can be created.
    public func resolve() -> SessionRef? {
        lock.lock()
        defer { lock.unlock() }
        if let active { return active }
        if let pending = proposed {
            active = pending
            self.proposed = nil
            return active
        }
        guard let created = makeSession() else { return nil }
        active = created
        return active
    }

    /// Identity for a request that is about to be stored.
    public func attribution() -> SessionAttribution {
        guard let ref = resolve() else {
            lock.lock()
            unattributedCount += 1
            lock.unlock()
            return .unattributed
        }
        return .attributed(ref.id.uuidString)
    }

    /// Ends the run. The identity is cleared so the next run cannot reuse it.
    public func end() {
        lock.lock()
        active = nil
        proposed = nil
        lock.unlock()
    }

    public var current: SessionRef? {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    /// Number of requests that could not be attributed since launch. A non-zero
    /// value is a defect signal, surfaced in diagnostics rather than hidden.
    public var unattributedRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return unattributedCount
    }
}
