//
//  RequestSessionAttributor.swift
//  TraceProxy
//
//  Single point where a captured request receives its session identity.
//
//  Discussion: `NetworkRequest.sessionId` is optional because manual, replayed and
//  browsed requests legitimately have no capture session. The proxy, however, must
//  never persist a captured request without one. This type is the only place that
//  decides that, so the rule cannot be forgotten at a call site.
//

import Foundation
import TraceCore

/// Supplies the session identity for captured requests.
public protocol CapturedSessionIdentifying: AnyObject, Sendable {
    /// The session a request must be filed under, or `nil` when recording is off.
    func sessionID(forRequestStartedAt timestamp: Date) -> UUID?

    /// Returns the request with its session identity filled in, or `nil` when the
    /// request must not be stored at all.
    func attributed(_ request: NetworkRequest) -> NetworkRequest?
}

extension CapturedSessionIdentifying {
    public func attributed(_ request: NetworkRequest) -> NetworkRequest? {
        guard let sessionID = sessionID(forRequestStartedAt: request.timestamp) else { return nil }
        var attributed = request
        attributed.sessionId = sessionID
        return attributed
    }
}

/// Default implementation backed by the shared recording state machine and session registry.
public final class CapturedSessionAttributor: CapturedSessionIdentifying, @unchecked Sendable {
    public static let shared = CapturedSessionAttributor(
        stateMachine: RecordingControl.shared.stateMachine,
        registry: RecordingControl.shared.registry
    )

    private let stateMachine: RecordingStateMachine
    private let registry: SessionRegistry

    public init(stateMachine: RecordingStateMachine, registry: SessionRegistry) {
        self.stateMachine = stateMachine
        self.registry = registry
    }

    public func sessionID(forRequestStartedAt timestamp: Date) -> UUID? {
        guard let admission = stateMachine.admission() else { return nil }
        guard admission.allows(startedAt: timestamp) else { return nil }
        guard case let .attributed(id) = registry.attribution() else { return nil }
        return UUID(uuidString: id)
    }
}
