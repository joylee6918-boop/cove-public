import Foundation

enum CoveUsagePresentation {
    static func resetTitle(_ card: CoveResetCredit) -> String {
        let title = card.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if title.lowercased() == "full reset" { return "完全重置" }
        return title.isEmpty ? "额度重置卡" : title
    }

    static func planName(_ raw: String?) -> String {
        switch raw?.lowercased() {
        case "pro", "prolite": return "Pro"
        case "plus": return "Plus"
        case .some(let value): return value
        case .none: return "未知"
        }
    }

    // Also normalize the previous backend response during a staged upgrade.
    // Model-specific Spark buckets must never stand in for account limits.
    static func accountWindows(_ windows: [UsageWindow]) -> [UsageWindow] {
        var selected: [String: UsageWindow] = [:]
        for var window in windows {
            let kind: String
            switch window.id {
            case "codex-5h": kind = "5h"
            case "codex-weekly": kind = "weekly"
            case "codex-primary", "codex-secondary":
                let title = window.title.replacingOccurrences(of: " ", with: "")
                if title.contains("5小时") { kind = "5h" }
                else if title.contains("每周") || title.contains("周额度") { kind = "weekly" }
                else { continue }
            default: continue
            }
            guard window.usedPercent.isFinite else { continue }
            window.id = "codex-" + kind
            window.title = kind == "5h" ? "5 小时窗口" : "周额度"
            selected[kind] = window
        }
        return ["5h", "weekly"].compactMap { selected[$0] }
    }
}

/// A small durable intent, separate from chat caches. No token or account name
/// is persisted: the caller supplies a one-way endpoint/credential scope hash.
struct CoveResetIntentJournal {
    let fileURL: URL

    init(scope: String, directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CoveResetCards", isDirectory: true)
        fileURL = root.appendingPathComponent(scope + ".json")
    }

    func load() throws -> CoveResetOperation? {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let operation = try decoder.decode(CoveResetOperation.self, from: data)
        guard UUID(uuidString: operation.idempotencyKey) != nil,
              ["dispatching", "unknown", "completed"].contains(operation.state) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return operation
    }

    func save(_ operation: CoveResetOperation) throws {
        guard UUID(uuidString: operation.idempotencyKey) != nil else { throw CocoaError(.fileWriteUnknown) }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        #endif
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(operation)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: fileURL.path)
        #endif
        // Read back the exact bytes before any consume request is allowed.
        guard try Data(contentsOf: fileURL) == data else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A null/latest-unrelated server response cannot erase an uncertain local
    /// attempt. Only the matching receipt can resolve that attempt.
    static func reconcile(local: CoveResetOperation?, remote: CoveResetOperation?) throws -> CoveResetOperation? {
        guard let local, !local.isResolved else { return remote ?? local }
        guard let remote else { return local }
        guard remote.idempotencyKey == local.idempotencyKey else {
            if !remote.isResolved { throw CocoaError(.fileReadCorruptFile) }
            return local
        }
        guard remote.creditID == local.creditID else { throw CocoaError(.fileReadCorruptFile) }
        return remote
    }
}
