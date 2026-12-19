import Foundation

/// Freefall-style "Six Clocks" per-step latency record.
/// Tracks: observation, transport, inference, dispatch, appResponse, and feedback (in milliseconds).
struct SixClocksRecord: Codable, Identifiable {
    let id: String
    let timestamp: String
    let goal: String
    let action: String
    let mode: String
    let observationMs: Int
    let transportMs: Int
    let inferenceMs: Int
    let dispatchMs: Int
    let appResponseMs: Int
    let feedbackMs: Int

    var totalMs: Int {
        observationMs + transportMs + inferenceMs + dispatchMs + appResponseMs + feedbackMs
    }
}

final class SixClocksTelemetry {
    static let shared = SixClocksTelemetry()

    private let lock = NSLock()
    private(set) var recentRecords: [SixClocksRecord] = []

    static var logFileURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".direct", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("telemetry.jsonl")
    }

    func record(
        goal: String,
        action: String,
        mode: String,
        observationMs: Int,
        transportMs: Int,
        inferenceMs: Int,
        dispatchMs: Int,
        appResponseMs: Int,
        feedbackMs: Int,
        persistToDisk: Bool
    ) -> SixClocksRecord {
        let rec = SixClocksRecord(
            id: UUID().uuidString,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            goal: String(goal.prefix(80)),
            action: String(action.prefix(60)),
            mode: mode,
            observationMs: max(0, observationMs),
            transportMs: max(0, transportMs),
            inferenceMs: max(0, inferenceMs),
            dispatchMs: max(0, dispatchMs),
            appResponseMs: max(0, appResponseMs),
            feedbackMs: max(0, feedbackMs)
        )

        lock.lock()
        recentRecords.append(rec)
        if recentRecords.count > 100 {
            recentRecords.removeFirst(recentRecords.count - 100)
        }
        lock.unlock()

        if persistToDisk, let data = try? JSONEncoder().encode(rec), var line = String(data: data, encoding: .utf8) {
            line.append("\n")
            let url = Self.logFileURL
            if FileManager.default.fileExists(atPath: url.path),
               let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile()
                if let d = line.data(using: .utf8) { fh.write(d) }
                try? fh.close()
            } else {
                try? line.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        return rec
    }

    func snapshotRecords() -> [SixClocksRecord] {
        lock.lock()
        defer { lock.unlock() }
        return recentRecords
    }

    static func loadPersistedRecords(limit: Int = 30) -> [SixClocksRecord] {
        guard let content = try? String(contentsOf: logFileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        let lines = content.split(separator: "\n").suffix(limit)
        return lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(SixClocksRecord.self, from: data)
        }
    }

    static func formatReplayTable(_ records: [SixClocksRecord]) -> String {
        guard !records.isEmpty else {
            return "No Six Clocks telemetry recorded yet. Enable telemetry logging in Direct Settings or run a task."
        }
        var out = "ACTION                        | OBS(ms) | XPORT | INFER | DISP | APP  | FDBK | TOTAL\n"
        out += "------------------------------+---------+-------+-------+------+------+------+------\n"
        for r in records {
            let act = r.action.padding(toLength: 29, withPad: " ", startingAt: 0)
            out += String(
                format: "%@ | %7d | %5d | %5d | %4d | %4d | %4d | %5d\n",
                act, r.observationMs, r.transportMs, r.inferenceMs, r.dispatchMs, r.appResponseMs, r.feedbackMs, r.totalMs
            )
        }
        return out
    }
}
