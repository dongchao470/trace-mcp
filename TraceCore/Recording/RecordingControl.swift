//
//  RecordingControl.swift
//  TraceCore
//
//  Process-wide recording control surfaces.
//
//  Discussion: `CaptureRecordingState` (the write barrier) and `SessionRegistry`
//  (the session identity) must always describe the same instant. Both live in
//  TraceCore and are reached through this single accessor so no module can build a
//  second, disagreeing pair.
//
//  The machine's stop hook waits for writes that the gate had already admitted, and
//  every transition is published to the shared container so the app can render the
//  state even when an IPC reply is lost.
//

import Foundation

/// Shared recording control surfaces used by the gate, the proxy and the tunnel provider.
public final class RecordingControl: @unchecked Sendable {
    public static let shared = RecordingControl()

    public let stateMachine = RecordingStateMachine(
        onWillStop: { _ in
            // The phase is already `.stopping`, so the gate admits nothing new. Writes that
            // were admitted before the flip are still running and must finish first.
            await CaptureRecordingState.shared.drainPendingWrites()
        },
        onDidChange: { snapshot in
            RecordingSnapshotStore.publish(snapshot)
        }
    )
    public let registry = SessionRegistry()

    private init() {}
}
