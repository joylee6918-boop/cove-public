"""Execute shipping reset models/journal/Store methods on Mac with fake HTTP.
No simulator, real account request, key, model call, or real card consumption.
"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
models = (root / 'ios/Cove/Models.swift').read_text()
store = (root / 'ios/Cove/CoveStore.swift').read_text()
presentation = (root / 'ios/Cove/CoveUsagePresentation.swift').read_text()

def block(source, marker):
    start = source.index(marker)
    brace = source.index('{', start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]

model_types = '\n'.join(block(models, name) for name in [
    'struct UsageWindow:', 'struct UsageSnapshot:', 'struct CoveResetCredits:',
    'struct CoveResetCredit:', 'struct CoveResetOperation:',
    'struct CoveResetOperationEnvelope:', 'enum CoveJSON'])
methods = store[store.index('    private var resetServiceScope:'):store.index('    /// Read-only status recovery;')]
# All methods are copied verbatim. Only Combine publication is unnecessary in
# this pure Foundation harness; the full app build type-checks the real class.
code = '''
import Foundation
import CryptoKit
''' + model_types + '\n' + block(presentation, 'enum CoveUsagePresentation') + '\n' + block(presentation, 'struct CoveResetIntentJournal') + '''
enum CoveError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}
@MainActor final class Harness {
    var usage: UsageSnapshot?
    var resetOperation: CoveResetOperation?
    var resetHistory: [CoveResetOperation]?
    var resetCardError: String?
    var isRefreshingResetCards = false, isUsingResetCard = false, resetStatusKnown = false
    var resetJournalReady = false
    var resetJournalScope: String?
    var resetRefreshID: UUID?, resetMutationID: UUID?
    let resetIntentDirectory: URL?
    var connectedURL: URL? = URL(string: "https://example.invalid/cove")
    var connectedToken = "fake-test-only-token"
    var generation = UUID()
    var previewMode = false, healthForegroundActive = true, isConnected = true
    var remote: CoveResetOperation?
    var remoteError: String?
    var remoteHistory: [CoveResetOperation]? = []
    var posts: [[String: Any]] = []
    var reads = 0
    var failPOST = false
    var shouldChangeGeneration = false
    var snapshot = UsageSnapshot(plan: "synthetic", updatedAt: Date(), windows: [], error: nil,
        resetCredits: CoveResetCredits(availableCount: 3, credits: [
            CoveResetCredit(id: "card-a", resetType: "codexRateLimits", status: "available", grantedAt: nil, expiresAt: Date().addingTimeInterval(3600), title: "Full reset", description: nil),
            CoveResetCredit(id: "card-b", resetType: "codexRateLimits", status: "available", grantedAt: nil, expiresAt: Date().addingTimeInterval(7200), title: "Full reset", description: nil)
        ]), resetSupported: true)
    init(_ directory: URL) { resetIntentDirectory = directory }
    func readable(_ error: Error) -> String { error.localizedDescription }
    func request<T: Decodable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        if path == "v1/usage" { reads += 1; return snapshot as! T }
        if path == "v1/usage/reset-operation" {
            reads += 1
            return CoveResetOperationEnvelope(supported: true, operation: remote, error: remoteError, history: remoteHistory) as! T
        }
        precondition(path == "v1/usage/reset" && method == "POST")
        let body = body!
        let persisted = try CoveResetIntentJournal(scope: resetServiceScope!, directory: resetIntentDirectory).load()!
        precondition(persisted.creditID == body["creditID"] as? String, "Exact selected card must be durable")
        precondition(persisted.idempotencyKey == body["idempotencyKey"] as? String,
                     "Intent must be durable before sending")
        posts.append(body)
        if shouldChangeGeneration { generation = UUID(); return CoveResetOperationEnvelope(supported: true, operation: remote, error: nil) as! T }
        if failPOST { throw CoveError.message("synthetic timeout") }
        let now = Date()
        remote = CoveResetOperation(idempotencyKey: body["idempotencyKey"] as! String, creditID: body["creditID"] as? String,
             state: "completed", outcome: "reset", createdAt: now, updatedAt: now, error: nil)
        snapshot.resetCredits?.availableCount = 2
        remoteHistory = [remote!]
        return CoveResetOperationEnvelope(supported: true, operation: remote, error: nil) as! T
    }
''' + methods + '''
    func run() async throws {
        let old = Data("{\\"plan\\":null,\\"updatedAt\\":\\"2026-11-10T00:00:00Z\\",\\"windows\\":[],\\"error\\":null}".utf8)
        let legacy = try CoveJSON.decoder().decode(UsageSnapshot.self, from: old)
        precondition(legacy.resetCredits == nil && legacy.resetSupported == nil)
        await refreshResetCards()
        precondition(canUseResetCard && posts.isEmpty && reads == 2)
        precondition(resetHistory?.isEmpty == true)
        precondition(CoveUsagePresentation.resetTitle(snapshot.resetCredits!.credits![0]) == "完全重置")
        let originalCards = snapshot.resetCredits!.credits!
        snapshot.resetCredits!.credits = [originalCards[0]]
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(posts.isEmpty && resetCardError != nil, "Disappeared selected card must not be replaced")
        var expired = originalCards[1]; expired.expiresAt = Date().addingTimeInterval(-10)
        snapshot.resetCredits!.credits = [originalCards[0], expired]
        await refreshResetCards()
        precondition(!canUseResetCredit("card-b"))
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(posts.isEmpty, "Expired selected card must not consume another card")
        snapshot.resetCredits!.credits = originalCards
        remoteHistory = nil
        await refreshResetCards()
        precondition(resetHistory == nil, "Missing history is unknown, not empty")
        remoteHistory = []
        await refreshResetCards()
        await useResetCard(confirmationContext: resetConfirmationContext)
        precondition(posts.isEmpty, "New requests require explicit card selection")
        let confirmation = resetConfirmationContext
        generation = UUID()
        await useResetCard(creditID: "card-b", confirmationContext: confirmation)
        precondition(posts.isEmpty, "Stale confirmation must not consume on a new connection generation")
        failPOST = true
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(posts.count == 1 && resetOperation?.isResolved == false && !canUseResetCard)
        let firstID = resetOperation!.idempotencyKey
        precondition(resetOperation!.creditID == "card-b" && posts[0]["creditID"] as? String == "card-b")
        precondition(!canRetryResetCard, "Uncertain HTTP result must be refreshed before retry")
        await refreshResetCards()
        precondition(canRetryResetCard && resetOperation!.idempotencyKey == firstID)
        let relaunched = Harness(resetIntentDirectory!)
        await relaunched.refreshResetCards()
        precondition(relaunched.canRetryResetCard && !relaunched.canUseResetCard)
        precondition(relaunched.resetOperation!.idempotencyKey == firstID)
        remoteError = "synthetic account lookup unavailable"
        await refreshResetCards()
        precondition(resetOperation!.idempotencyKey == firstID && !canRetryResetCard)
        remoteError = nil
        await refreshResetCards()
        failPOST = false
        await useResetCard(retry: true, creditID: "card-a", confirmationContext: resetConfirmationContext)
        precondition(posts.count == 2 && posts[1]["idempotencyKey"] as? String == firstID)
        precondition(posts[1]["creditID"] as? String == "card-b", "Retry cannot switch selected card")
        precondition(resetHistory?.first?.idempotencyKey == firstID)
        precondition(resetOperation?.isResolved == true && usage?.resetCredits?.availableCount == 2)
        precondition(resetOperation?.statusText == "已使用一张重置卡")
        previewMode = true
        let postCount = posts.count, readCount = reads
        await refreshResetCards()
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(posts.count == postCount && reads == readCount && !canUseResetCard)
        previewMode = false
        connectedToken = "another-fake-owner-token"
        remote = nil; remoteHistory = []
        await refreshResetCards()
        precondition(resetHistory?.isEmpty == true)
        precondition(resetOperation == nil && canUseResetCard, "Credential scopes must not share intents")
        isUsingResetCard = true
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(posts.count == postCount, "Double taps must not start another request")
        isUsingResetCard = false
        shouldChangeGeneration = true
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(resetOperation?.isResolved == false, "Late result must not settle a new generation")
        let beforeFailure = posts.count
        resetJournalScope = nil
        try Data("broken".utf8).write(to: CoveResetIntentJournal(scope: resetServiceScope!, directory: resetIntentDirectory).fileURL)
        await refreshResetCards()
        precondition(!canUseResetCard && !canRetryResetCard)
        await useResetCard(creditID: "card-b", confirmationContext: resetConfirmationContext)
        precondition(posts.count == beforeFailure, "Corrupt journal must fail closed")
        let stillCorrupt = try Data(contentsOf: CoveResetIntentJournal(scope: resetServiceScope!, directory: resetIntentDirectory).fileURL)
        precondition(stillCorrupt == Data("broken".utf8), "Do not overwrite a corrupt intent")
    }
}
@main struct Main {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cove-reset-ios-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = CoveResetIntentJournal(scope: "synthetic", directory: root)
        let emptyJournal = try journal.load()
        precondition(emptyJournal == nil)
        let now = Date(timeIntervalSince1970: 1794268800)
        let pending = CoveResetOperation(idempotencyKey: UUID().uuidString.lowercased(), creditID: nil,
             state: "unknown", outcome: nil, createdAt: now, updatedAt: now, error: nil)
        try journal.save(pending)
        let loadedJournal = try journal.load()
        precondition(loadedJournal == pending)
        let attrs = try FileManager.default.attributesOfItem(atPath: journal.fileURL.path)
        precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        var unrelated = pending; unrelated.idempotencyKey = UUID().uuidString.lowercased()
        do { _ = try CoveResetIntentJournal.reconcile(local: pending, remote: unrelated); fatalError("Expected collision") } catch {}
        unrelated.state = "completed"; unrelated.outcome = "noCredit"
        let stillPending = try CoveResetIntentJournal.reconcile(local: pending, remote: unrelated)
        precondition(stillPending == pending)
        var malformed = pending; malformed.state = "completed"; malformed.outcome = "future-unknown-outcome"
        precondition(!malformed.isResolved)
        try await Harness(root.appendingPathComponent("store")).run()
        let legacyStore = Harness(root.appendingPathComponent("legacy"))
        await legacyStore.refreshResetCards()
        let legacyScope = SHA256.hash(data: Data("https://example.invalid/cove\\nfake-test-only-token".utf8)).map { String(format: "%02x", $0) }.joined()
        try CoveResetIntentJournal(scope: legacyScope, directory: root.appendingPathComponent("legacy")).save(pending)
        let relaunchedLegacy = Harness(root.appendingPathComponent("legacy"))
        await relaunchedLegacy.refreshResetCards()
        await relaunchedLegacy.useResetCard(retry: true, creditID: "card-a", confirmationContext: relaunchedLegacy.resetConfirmationContext)
        precondition(relaunchedLegacy.posts.count == 1 && relaunchedLegacy.posts[0]["creditID"] == nil,
                     "Legacy pending nil card selection must not be changed on retry")
        print("PASS: actual Swift reset models/journal/Store methods; legacy decode, unknown vs zero, durable-before-send, reload recovery, same-ID/same-card retry including legacy nil, explicit selected card and expired/disappeared no-substitution, history unknown/empty, stale-confirmation and late-result fences, preview, double-tap, credential scope, corrupt-journal fail-closed; fake HTTP only")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='cove-reset-swift-') as tmp:
    source = Path(tmp) / 'ResetLogic.swift'
    executable = Path(tmp) / 'check'
    source.write_text(code)
    subprocess.run(['swiftc', '-parse-as-library', str(source), '-o', str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
