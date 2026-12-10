//
//  RecordingSnapshotStore.swift
//  TraceCore
//
//  Persists the recording snapshot in the shared App Group container.
//
//  Discussion: The main app used to learn the recording state only from an IPC reply.
//  When that reply was lost or arrived out of order the app fell back to "unknown",
//  which the UI rendered as a permanent "check capture state" button. The extension
//  now writes the authoritative snapshot — with a monotonic generation — to a file the
//  app reads directly. A lost reply can no longer make the state unknown.
//

import Foundation

public enum RecordingSnapshotStore {
    /// File name inside the shared container.
    public static let fileName = "recording-snapshot.json"

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static var fileURL: URL? {
        AppGroupStorage.shared.containerURL?.appendingPathComponent(fileName)
    }

    /// Writes the snapshot atomically. Older generations are refused so a delayed
    /// write from a previous transition cannot overwrite a newer state.
    public static func publish(_ snapshot: RecordingSnapshot) {
        guard let url = fileURL else { return }
        if let existing = load(), !snapshot.isNewer(than: existing), existing.generation != snapshot.generation {
            return
        }
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The newest snapshot that could be read, or `nil` when none exists yet.
    public static func load() -> RecordingSnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(RecordingSnapshot.self, from: data)
    }

    /// Removes the snapshot. Only used when the user explicitly resets the app.
    public static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
