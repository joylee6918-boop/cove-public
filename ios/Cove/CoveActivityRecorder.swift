import Foundation
import UIKit
import Combine
import BackgroundTasks

private final class ActivityResponseBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int: Data] = [:]
    func append(_ data: Data, id: Int) {
        lock.lock(); defer { lock.unlock() }
        var value = values[id] ?? Data()
        // Never retain arbitrary server error pages or credentials in a response log.
        value.append(data.prefix(max(0, 16384 - value.count)))
        values[id] = value
    }
    func take(_ id: Int) -> Data {
        lock.lock(); defer { lock.unlock() }
        return values.removeValue(forKey: id) ?? Data()
    }
}

@MainActor
final class CoveActivityRecorder: NSObject, ObservableObject {
    static let sessionID = "com.example.cove.app-activity.upload"
    static let taskID = "com.example.cove.app-activity.retry"
    private static var instance: CoveActivityRecorder?
    static var shared: CoveActivityRecorder {
        if let instance { return instance }
        let value = CoveActivityRecorder(); instance = value; return value
    }
    static func configure(preview: Bool = ProcessInfo.processInfo.arguments.contains("--preview")) {
        if preview {
            instance?.previewPaused = true
            instance?.session.getAllTasks { $0.forEach { $0.cancel() } }
            return
        }
        let recorder = shared
        recorder.previewPaused = false
        Task { await recorder.schedule() }
    }
    static func registerBackgroundTask() {
        guard !ProcessInfo.processInfo.arguments.contains("--preview") else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { task in
            Task { @MainActor in
                Self.shared.plannedRetry = nil
                let work = Task { await Self.shared.schedule() }
                task.expirationHandler = { work.cancel() }
                await work.value
                task.setTaskCompleted(success: !work.isCancelled)
            }
        }
    }

    @Published private(set) var state = ActivityQueueSummary()
    @Published private(set) var error: String?
    private let worker: ActivityJournalWorker
    private var configurationVersion: UInt = 0
    private var configurationEdits = 0
    private var plannedRetry: Date?
    private let retryQueue = DispatchQueue(label: "cove.activity.retryPlan", qos: .utility)
    private var pumping = false
    private var pumpAgain = false
    private var previewPaused = false
    private var backgroundCompletion: (() -> Void)?
    private let responses = ActivityResponseBuffer()
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        configuration.sessionSendsLaunchEvents = true
        configuration.waitsForConnectivity = true
        configuration.isDiscretionary = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    private override init() {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        worker = ActivityJournalWorker(directory: root.appendingPathComponent("CoveAppActivity", isDirectory: true))
        super.init()
    }
    private func editConfiguration(_ edit: @escaping @Sendable (AppActivityQueue) throws -> Void) async throws {
        configurationVersion &+= 1; configurationEdits += 1
        defer { configurationEdits -= 1; Task { await schedule() } }
        try await worker.perform(edit)
    }
    func setEnabled(_ enabled: Bool) async {
        do { try await editConfiguration { try $0.setEnabled(enabled) } }
        catch { self.error = error.localizedDescription }
    }
    func save(recipient: ActivityRecipient, baseURL: String, token: String, enabled: Bool) async throws {
        try await editConfiguration { queue in
        let credentials = CoveKeychainCredentials()
        let base = try AppActivityQueue.validatedBaseURL(baseURL)
        try queue.validateDestinationChange(recipient, baseURL: base)
        let old = try queue.snapshot().destinations.first { $0.id == recipient }
        let account = "app-activity.\(recipient.rawValue).\(UUID().uuidString)"
        let secret: String
        if token.isEmpty, let old, old.baseURL == base, let value = credentials.read(account: old.credentialAccount) {
            secret = value
        } else { secret = token.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (32...256).contains(secret.utf8.count), secret.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw ActivityQueueError.message("请提供这个接收端独立的上报密钥，不是聊天连接密钥。")
        }
        // Store in Keychain before committing the reference. A failed journal write never loses the old config.
        try credentials.write(secret, account: account)
        try queue.configure(ActivityDestination(id: recipient, baseURL: base, credentialAccount: account, enabled: enabled))
        }
    }
    func record(app: ActivityApp, action: ActivityAction) async throws {
        guard !previewPaused, !ProcessInfo.processInfo.arguments.contains("--preview") else { return }
        let captured = Date()
        do { try await worker.perform { _ = try $0.enqueue(app: app, action: action, at: captured) } }
        catch { await schedule(); throw error } // a full journal must still be able to drain
        // Wait only for local URLSession task scheduling, never for a network response.
        await schedule()
    }
    func retry() async {
        do { try await editConfiguration { try $0.retry() } }
        catch { self.error = error.localizedDescription }
    }
    func discardPending() async {
        do { try await editConfiguration { try $0.discardPending() } }
        catch { self.error = error.localizedDescription }
    }
    func handleBackgroundEvents(completion: @escaping () -> Void) {
        backgroundCompletion = completion
        _ = session // Reattach the same background session after an OS relaunch.
    }
    func schedule() async {
        guard !previewPaused else { return }
        guard configurationEdits == 0 else { return }
        if pumping { pumpAgain = true; return }
        let version = configurationVersion
        pumping = true
        defer {
            pumping = false
            if pumpAgain { pumpAgain = false; Task { await schedule() } }
        }
        do {
            let tasks = await session.allTasks
            guard !previewPaused, !Task.isCancelled else { return }
            let plan = try await worker.plan(tasks: tasks.map { ActivityUploadIdentity($0.taskDescription) })
            guard !previewPaused, !Task.isCancelled, version == configurationVersion, configurationEdits == 0 else { return }
            if state != plan.summary { state = plan.summary }
            if error != nil { error = nil }
            for i in plan.staleTasks { tasks[i].cancel() }
            for upload in plan.uploads {
                let destination = upload.destination, identity = upload.identity, file = upload.file
                let secret = await worker.perform { _ in CoveKeychainCredentials().read(account: destination.credentialAccount) }
                guard !previewPaused, !Task.isCancelled, version == configurationVersion, configurationEdits == 0 else { return }
                guard let secret, !secret.isEmpty else {
                    try await worker.perform { try $0.apply(.blockDestination("上报密钥暂时不可读，请解锁并检查配置。"), identity: identity) }
                    pumpAgain = true; continue
                }
                var request = URLRequest(url: destination.endpoint)
                request.httpMethod = "POST"
                request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let task = session.uploadTask(with: request, fromFile: file)
                task.taskDescription = identity.encoded
                task.resume()
            }
            scheduleRetry(next: plan.next)
        } catch {
            self.error = "暂时无法安排上传，未将任何记录标为成功。打开 Cove 后会再次尝试。"
        }
    }
    private func scheduleRetry(next: Date?) {
        let identifier = Self.taskID
        guard let next else {
            if plannedRetry != nil { retryQueue.async { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) } }
            plannedRetry = nil; return
        }
        let earliest = max(next, Date().addingTimeInterval(30))
        if let plannedRetry, plannedRetry > Date(), plannedRetry <= earliest { return }
        plannedRetry = earliest
        retryQueue.async {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            let request = BGProcessingTaskRequest(identifier: identifier)
            request.requiresNetworkConnectivity = true
            request.earliestBeginDate = earliest
            BGTaskScheduler.shared.submitTaskRequest(request) { _ in
                // Pending remains durable even if iOS declines a background request.
            }
        }
    }
    private func completed(identity: ActivityUploadIdentity, status: Int?, data: Data, failed: Bool, finalURL: URL?) async {
        guard !previewPaused else { return }
        do {
            let outcome = ActivityUploadOutcome.classify(status: status, data: data, expectedID: identity.eventID, transportFailed: failed)
            try await worker.perform { try $0.apply(outcome, identity: identity, finalURL: failed ? nil : finalURL) }
            await schedule()
        } catch { self.error = "回执暂时未能存入手机；原事件 ID 已保留，不会生成新事件重传。" }
    }
}

extension CoveActivityRecorder: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        responses.append(data, id: dataTask.taskIdentifier)
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let data = responses.take(task.taskIdentifier)
        guard let identity = ActivityUploadIdentity(task.taskDescription) else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let failed = error != nil
        let finalURL = task.response?.url
        Task { @MainActor in await completed(identity: identity, status: status, data: data, failed: failed, finalURL: finalURL) }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                               willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                               completionHandler: @escaping (URLRequest?) -> Void) {
        // Refuse when URLSession exposes the redirect. Background transfers can follow
        // redirects internally, so completed() also rejects a changed final URL.
        completionHandler(nil)
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            await schedule()
            let completion = backgroundCompletion; backgroundCompletion = nil
            completion?()
        }
    }
}
