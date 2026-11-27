import SwiftUI
import Combine
import Photos
import PhotosUI
import CoreTransferable
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import UIKit

// The host retains one model. Only the badge/sheet need to observe it; edits,
// thumbnails and polling do not publish changes to the chat's object graph.
@MainActor
final class CoveImageBoardModel: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    fileprivate private(set) var page: BoardPage?
    private weak var store: CoveStore?
    @Published private(set) var reveal: String?
    func takeReveal() { if reveal != nil { reveal = nil } }
    var unread: Bool {
        guard let store, let page, page.matches(store) else { return false }
        return page.record.unread
    }

    init() {}

    // Local only. Also safe to call on host appearance / pairing changes.
    func refresh(store: CoveStore) {
        if self.store === store, page?.matches(store) == true { return }
        page?.retire()
        takeReveal()
        objectWillChange.send()
        self.store = store
        let next = BoardPage(store: store)
        next.badgeChanged = { [weak self, weak next] in
            if self?.page === next { self?.objectWillChange.send() }
        }
        next.didInstall = { [weak self, weak next] name in
            guard let self, let next, self.page === next, next.live else { return }
            self.reveal = name
        }
        page = next
        if next.record.unread { reveal = next.record.result }
    }

    // No board archive means no disk setup, catalog fetch or polling on chat launch.
    func resumeExisting(store: CoveStore) {
        let scope = BoardScope(store)
        if page == nil && !FileManager.default.fileExists(atPath: scope.directory.appending(path: "board.json").path) { return }
        refresh(store: store)
        if store.isConnected, page?.record.pending != nil { page?.recover(automatic: true) } // GET original ID only; respect an explicit pause
    }
}

/// Presentation is local to chat. Never switch tabs, interrupt an editor, or raise a system notification.
struct CoveBoardPresentation: ViewModifier {
    @ObservedObject var board: CoveImageBoardModel
    let store: CoveStore
    @Binding var presented: Bool
    let onChat: Bool, occupied: Bool, editing: Bool
    @Environment(\.scenePhase) private var phase
    @State private var detent: PresentationDetent = .fraction(0.78)
    @State private var tapToView: String?

    private var eligible: Bool { onChat && phase == .active && !occupied }
    private var revealKey: String { "\(board.reveal ?? "")|\(eligible)|\(editing)|\(presented)" }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if eligible, !presented, board.unread, let id = board.reveal, tapToView == id {
                    Button {
                        detent = .large; board.takeReveal(); presented = true
                    } label: {
                        Label("画好了 · 查看作品", systemImage: "photo.artframe")
                            .font(.subheadline.weight(.semibold)).padding(.horizontal, 16).frame(minHeight: 44)
                            .background(.regularMaterial, in: Capsule())
                    }.buttonStyle(.plain).padding(.top, 6).accessibilityIdentifier("board.ready")
                }
            }
            .task(id: "\(onChat)|\(phase == .active)|\(store.imageBoardScope ?? "")|\(store.isConnected)") {
                if onChat && phase == .active { board.resumeExisting(store: store) }
            }
            .task(id: revealKey) {
                guard let id = board.reveal, board.unread, eligible else { return }
                if presented { board.takeReveal(); return }
                if editing { tapToView = id; return }
                guard tapToView != id else { return }
                // Give an outgoing photo/menu/sheet animation time to finish. Never dismiss another controller.
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard board.reveal == id, board.unread, !presented else { return }
                let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .first { $0.activationState == .foregroundActive }?.keyWindow
                guard let window, window.rootViewController?.presentedViewController == nil else { tapToView = id; return }
                detent = .large; board.takeReveal(); presented = true
            }
            .sheet(isPresented: $presented, onDismiss: { detent = .fraction(0.78) }) {
                CoveImageBoardSheet(board: board, store: store)
                    .presentationDetents([.fraction(0.78), .large], selection: $detent)
                    .presentationCornerRadius(30)
                    .presentationDragIndicator(.visible)
            }
    }
}

private struct BoardScope: Hashable {
    let service: String?
    let preview: Bool
    @MainActor init(_ store: CoveStore) { service = store.imageBoardScope; preview = store.previewMode }
    var online: Bool { !preview && service?.isEmpty == false }
    #if DEBUG && targetEnvironment(simulator)
    static let qaDirectory = FileManager.default.temporaryDirectory.appending(path: "atelier-ui-" + UUID().uuidString)
    var fixture: Bool { preview && ProcessInfo.processInfo.arguments.contains("--board-result-qa") }
    #endif
    var directory: URL {
        #if DEBUG && targetEnvironment(simulator)
        if fixture { return Self.qaDirectory }
        #endif
        let key = (preview ? "preview:" : "board:") + (service.map { "service:" + $0 } ?? "unpaired")
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appending(path: "CoveImageBoard/" + hash, directoryHint: .isDirectory)
    }
}

private struct BoardRecord: Codable {
    var prompt = ""
    var model = "gpt-image-1"
    var reference: String? // Build 100 and earlier stored a single filename.
    var references: [String]?
    var referenceNames: [String] {
        get { references ?? reference.map { [$0] } ?? [] }
        set { references = newValue; reference = nil }
    }
    var result: String?
    var mime: String?
    var pending: String?
    var waitPaused: Bool? // Optional for pre-pause board.json files.
    var unread = false
}

private struct BoardChoice: Identifiable {
    let id: String, title: String
    let reference: Bool, available: Bool
    static let presets = ["gpt-image-1", "gpt-image-1-mini"].map {
        Self(id: $0, title: $0, reference: true, available: false)
    }
}

private enum BoardFailure: Error { case image, storage, batchTooLarge }

private nonisolated enum BoardMedia {
    static let protection: Data.WritingOptions = [.atomic, .completeFileProtection]
    static func preview(_ url: URL, pixels: Int) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Double, let h = props[kCGImagePropertyPixelHeight] as? Double,
              w > 0, h > 0, max(w,h) <= 65_536, w * h <= 160_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceShouldCache: false, kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw BoardFailure.image }
        return image
    }

    static func encodedReferences(_ urls: [URL]) throws -> [String] {
        var total = 0
        return try urls.map { url in
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { throw BoardFailure.image }
            total += data.count
            guard total <= 16 * 1024 * 1024 else { throw BoardFailure.batchTooLarge }
            return data.base64EncodedString()
        }
    }

    static func reference(_ url: URL) throws -> Data {
        guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes > 0, bytes <= 128 * 1024 * 1024 else { throw BoardFailure.image }
        for pixels in [1536, 1024, 640] {
            let data: Data = try autoreleasepool {
                let small = try preview(url, pixels: pixels)
                let buffer = NSMutableData()
                guard let dst = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw BoardFailure.image }
                CGImageDestinationAddImage(dst, small, [kCGImageDestinationLossyCompressionQuality: 0.83] as CFDictionary)
                guard CGImageDestinationFinalize(dst) else { throw BoardFailure.image }
                return buffer as Data
            }
            if data.count <= 2 * 1024 * 1024 { return data }
        }
        throw BoardFailure.image
    }
}

// Consume the provider's file while its URL is valid; never load the entire
// original photo into Data or hand a provider-owned URL back to the sheet.
private nonisolated struct BoardPhoto: Transferable {
    let jpeg: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            let url = file.file
            return try await Task.detached(priority: .userInitiated) {
                Self(jpeg: try BoardMedia.reference(url))
            }.value
        }
    }
}

@MainActor
private final class BoardPage: ObservableObject, Identifiable {
    let scope: BoardScope
    weak var store: CoveStore?
    let directory: URL
    var badgeChanged: (() -> Void)?
    var didInstall: ((String) -> Void)?
    private(set) var record = BoardRecord()
    @Published var choices = BoardChoice.presets
    @Published var notice: String?
    enum Stage: String {
        case idle = "", preparing = "正在准备参考图", submitting = "正在提交", querying = "正在查询原任务"
        case waiting = "等待服务出图", downloading = "正在取回原图"
    }
    @Published private(set) var stage = Stage.idle
    var running: Bool { stage != .idle }
    @Published var importing = false
    @Published var sending = false
    @Published private(set) var savingPhoto = false
    @Published private(set) var savedPhoto: URL?
    @Published private(set) var photoSaveError: String?
    @Published var picture: CGImage?
    private var retired = false, writable = false
    private var checkpoint: Task<Void, Never>?, job: Task<Void, Never>?
    private var importToken = UUID()

    init(store: CoveStore) {
        self.store = store
        scope = BoardScope(store)
        directory = scope.directory
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.protectionKey: FileProtectionType.complete])
            var dir = directory, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
            do { record = try JSONDecoder().decode(BoardRecord.self, from: Data(contentsOf: manifest)) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { }
            writable = true
            // Collect abandoned staging files after a crash, never another service's files.
            let kept = Set(record.referenceNames + [record.result].compactMap { $0 })
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where url.lastPathComponent.hasPrefix("asset-") && !kept.contains(url.lastPathComponent) { try? fm.removeItem(at: url) }
        } catch { notice = "本机画板暂时无法读取。请解锁设备后再打开；不会提交新任务。" }
    }
    var manifest: URL { directory.appending(path: "board.json") }
    func matches(_ store: CoveStore) -> Bool { !retired && self.store === store && scope == BoardScope(store) }
    var live: Bool { store.map { matches($0) } == true }
    var choice: BoardChoice? { choices.first { $0.id == record.model } }
    var ready: Bool {
        live && writable && scope.online && record.pending == nil && !running && !importing &&
        choice?.available == true && (record.referenceNames.isEmpty || choice?.reference == true)
    }
    func file(_ name: String?) -> URL? {
        guard let name, name.hasPrefix("asset-"), !name.contains("/") else { return nil }
        return directory.appending(path: name)
    }
    private func newFile(_ ext: String) -> URL { directory.appending(path: "asset-" + UUID().uuidString + "." + ext) }

    // Commit the pointer and job ID together. If a write fails, the previous
    // manifest (including any outstanding ID) remains authoritative.
    @discardableResult private func commit(_ next: BoardRecord) -> Bool {
        guard writable else { return false }
        do {
            try JSONEncoder().encode(next).write(to: manifest, options: BoardMedia.protection)
            objectWillChange.send()
            if next.unread != record.unread { badgeChanged?() }
            record = next
            return true
        } catch { notice = "画板未能保存到本机，请检查存储空间后重试。"; return false }
    }
    func type(_ text: String) {
        guard live else { return }
        record.prompt = text
        checkpoint?.cancel()
        checkpoint = Task {
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            flush()
        }
    }
    func flush() {
        guard checkpoint != nil else { return }
        checkpoint?.cancel(); checkpoint = nil
        commit(record)
    }
    func retire() {
        flush(); retired = true; job?.cancel(); job = nil; importToken = UUID()
        badgeChanged = nil; picture = nil
    }
    func select(_ id: String) {
        guard live else { return }
        var next = record; next.model = id; commit(next)
    }

    func open() async {
        guard live else { return }
        async let catalog: Void = loadChoices()
        if picture == nil, let name = record.result, let url = file(name) {
            let image = try? await Task.detached { try BoardMedia.preview(url, pixels: 1536) }.value
            guard live, !Task.isCancelled, name == record.result else { return }
            picture = image
            if image == nil { notice = "本机图片暂时无法读取。" }
        }
        await catalog
    }
    private func loadChoices() async {
        guard live, scope.online, let store else { return }
        do {
            let options = try await store.boardModels()
            guard live, !Task.isCancelled else { return }
            let list = options.map { BoardChoice(id: $0.id, title: $0.title, reference: $0.supportsReference, available: $0.available) }
            choices = list.isEmpty ? BoardChoice.presets : list
            if choice == nil, let first = list.first(where: { $0.available }) ?? list.first { select(first.id) }
        } catch {
            guard live, !Task.isCancelled else { return }
            choices = BoardChoice.presets
            if (error as? CoveHTTPError)?.status != 404 { notice = "暂时无法读取模型，草稿仍可编辑。" }
        }
    }
    func seen() {
        guard live, picture != nil, record.unread else { return }
        var next = record; next.unread = false; commit(next)
    }

    func removeRef(_ name: String) {
        guard live, !importing, !running, record.referenceNames.contains(name), let url = file(name) else { return }
        var next = record; next.referenceNames.removeAll { $0 == name }
        if commit(next) { try? FileManager.default.removeItem(at: url) }
    }
    func importRef(photos: [PhotosPickerItem] = [], result: URL? = nil) async {
        guard live, !importing, !running, !photos.isEmpty || (result != nil && result == file(record.result)) else { return }
        let token = UUID(); importToken = token; importing = true
        var staged: [URL] = []
        defer { if importToken == token { importing = false } }
        do {
            for i in 0..<(result == nil ? photos.count : 1) {
                guard live, importToken == token, !Task.isCancelled else { throw CancellationError() }
                let data: Data
                if let result { data = try await Task.detached { try BoardMedia.reference(result) }.value }
                else if let image = try await photos[i].loadTransferable(type: BoardPhoto.self) { data = image.jpeg }
                else { throw BoardFailure.image }
                let url = newFile("jpg"); staged.append(url)
                try await Task.detached { try data.write(to: url, options: BoardMedia.protection) }.value
            }
            guard live, importToken == token, !Task.isCancelled, result == nil || result == file(record.result) else { throw CancellationError() }
            var next = record; next.referenceNames += staged.map(\.lastPathComponent)
            guard commit(next) else { throw BoardFailure.storage }
            notice = nil
        } catch {
            for url in staged { try? FileManager.default.removeItem(at: url) }
            if live, importToken == token, !(error is CancellationError) { notice = "这批参考图未添加，已有图片保留。请检查照片或存储空间。" }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    // Only a synthetic result; run the normal persistence and presentation path after minimization.
    var fixtureCollapsed = false
    func startFixture() {
        guard scope.fixture, live, !running else { return }
        guard record.pending == nil else { return }
        let id = UUID().uuidString.lowercased()
        var next = record; next.pending = id; next.waitPaused = nil
        guard commit(next) else { return }
        waitForFixture(id)
    }
    private func waitForFixture(_ id: String) {
        fixtureCollapsed = false; stage = .waiting
        job = Task {
            defer { endJob() }
            do {
                for _ in 0..<250 where !fixtureCollapsed { try await Task.sleep(for: .milliseconds(80)) }
                guard live, fixtureCollapsed else { return }
                try await Task.sleep(for: .milliseconds(850))
                let png = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 32)).pngData { ctx in
                    UIColor.systemIndigo.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
                }
                try await install(CoveBoardImage(mime: "image/png", data: png), id: id)
            } catch { if !Task.isCancelled { finish(id, message: "测试样图未就绪") } }
        }
    }
    #endif

    func generate() {
        let prompt = record.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ready, !prompt.isEmpty, let store else { return }
        guard prompt.unicodeScalars.count <= 8192 else { notice = "提示词最长 8192 字。"; return }
        let model = record.model, id = UUID().uuidString.lowercased()
        let names = record.referenceNames, urls = names.compactMap { file($0) }
        guard urls.count == names.count else { notice = "参考图无法读取，请重新选择或移除。"; return }
        stage = .preparing; notice = nil
        job = Task {
            defer { endJob() }
            let refs: [String]
            do { refs = try await Task.detached { try BoardMedia.encodedReferences(urls) }.value }
            catch { if live, !Task.isCancelled { notice = (error as? BoardFailure) == .batchTooLarge ? "本次参考图合计超过 16 MiB，未提交。请减少图片或使用较小的原图。" : "参考图未能全部读取，未提交。" }; return }
            guard live, !Task.isCancelled else { return }
            var next = record; next.pending = id; next.waitPaused = nil
            guard commit(next) else { return } // write-ahead before the only POST
            stage = .submitting
            do {
                let first = try await store.boardSubmit(id: id, model: model, prompt: prompt, references: refs)
                guard live, !Task.isCancelled, record.waitPaused != true else { return }
                await follow(id, first: first, store: store)
            } catch {
                guard live, !Task.isCancelled, record.pending == id else { return }
                if let http = error as? CoveHTTPError, (400..<500).contains(http.status),
                   ![408, 409, 425, 499].contains(http.status) {
                    finish(id, message: http.status == 413 ? "这批参考图超过上传大小限制，未拆分提交。请使用较小的图片。" : "服务拒绝了生成请求（HTTP \(http.status)）。请检查模型或提示词。")
                } else if record.waitPaused != true { notice = "提交结果未知。请查询原任务，不会重复提交。" }
            }
        }
    }
    private func endJob() {
        // Pausing a read releases the UI immediately. Its old completion must not clear a newer read.
        if !Task.isCancelled { stage = .idle; job = nil }
    }
    func pauseWaiting() {
        guard live, running else { return }
        if record.pending != nil {
            var next = record; next.waitPaused = true
            guard commit(next) else { return }
        }
        // Do not interrupt the only POST or race it with a GET that could return a premature 404.
        if stage != .submitting { job?.cancel(); job = nil }
        stage = .idle
        notice = record.pending == nil ? "已停止准备，尚未提交。" : nil
    }
    func recover(automatic: Bool = false) {
        guard live, !running, let id = record.pending, let store else { return }
        if record.waitPaused == true {
            guard !automatic else { return }
            var next = record; next.waitPaused = nil
            guard commit(next) else { return }
        }
        if job != nil { stage = .submitting; return } // Reattach to the one POST still in flight.
        #if DEBUG && targetEnvironment(simulator)
        if scope.fixture { waitForFixture(id); return }
        #endif
        guard scope.online else { return }
        stage = .querying; notice = nil
        job = Task {
            defer { endJob() }
            await follow(id, first: nil, store: store)
        }
    }
    private func finish(_ id: String, message: String) {
        guard live, record.pending == id, !Task.isCancelled else { return }
        var next = record; next.pending = nil; next.waitPaused = nil
        if commit(next) { notice = message }
    }
    private func follow(_ id: String, first: CoveBoardJob?, store: CoveStore) async {
        var current = first
        do {
            for attempt in 0..<90 {
                guard live, record.pending == id, !Task.isCancelled else { return }
                let state: CoveBoardJob
                if let current { state = current }
                else {
                    do { state = try await store.boardJob(id) }
                    catch let e as CoveHTTPError where e.status == 404 || e.status == 410 {
                        finish(id, message: "服务未找到原任务或任务已过期。未重新提交。"); return
                    }
                }
                guard live, record.pending == id, !Task.isCancelled else { return }
                guard state.id.caseInsensitiveCompare(id) == .orderedSame else { notice = "服务返回的任务不匹配，请稍后查询。"; return }
                switch state.status.lowercased() {
                case "succeeded", "completed", "done", "success", "finished":
                    stage = .downloading
                    let image = try await store.boardImage(id)
                    guard live, record.pending == id, !Task.isCancelled else { return }
                    try await install(image, id: id)
                    return
                case "failed", "error", "cancelled", "canceled", "expired", "rejected":
                    finish(id, message: state.error == "Provider rejected the edit request" ? "模型未接受这次编辑请求，请检查参考图数量、大小或提示词。未拆单或自动重试。" : "生成未完成。可调整草稿后重新生成。"); return
                case "pending", "queued", "running", "processing", "submitted", "in_progress", "accepted":
                    stage = .waiting; current = nil
                    try await Task.sleep(for: .seconds(attempt < 5 ? 2 : 5))
                case "unknown":
                    finish(id, message: "服务无法确认这次出图结果，未自动重试。再次点生成将是新的请求，可能再次计费。"); return
                default: notice = "服务返回了未知状态。请稍后查询原任务。"; return
                }
            }
            if live { notice = "生成仍在进行，可稍后查询原任务。" }
        } catch {
            if live && !Task.isCancelled { notice = "暂未取回作品。原任务已保留，可再次查询。" }
        }
    }
    private func install(_ image: CoveBoardImage, id: String) async throws {
        guard let type = UTType(mimeType: image.mime), type.conforms(to: .image),
              let ext = type.preferredFilenameExtension else { throw BoardFailure.image }
        let url = newFile(ext), data = image.data
        do {
            let small = try await Task.detached {
                try data.write(to: url, options: BoardMedia.protection)
                return try BoardMedia.preview(url, pixels: 1536)
            }.value
            guard live, record.pending == id, !Task.isCancelled else { throw CancellationError() }
            let old = file(record.result)
            var next = record; next.result = url.lastPathComponent; next.mime = image.mime
            next.unread = true; next.pending = nil; next.waitPaused = nil
            guard commit(next) else { throw BoardFailure.storage }
            picture = small; notice = nil; photoSaveError = nil
            didInstall?(url.lastPathComponent)
            if let old { try? FileManager.default.removeItem(at: old) }
        } catch { try? FileManager.default.removeItem(at: url); throw error }
    }
    func saveToPhotos(_ url: URL) async {
        guard live, file(record.result) == url, savedPhoto != url, !savingPhoto else { return }
        savingPhoto = true; photoSaveError = nil
        defer { savingPhoto = false }
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        let access = current == .notDetermined ? await PHPhotoLibrary.requestAuthorization(for: .addOnly) : current
        guard live, file(record.result) == url else { return }
        guard access == .authorized || access == .limited else {
            photoSaveError = access == .restricted ? "系统限制了添加照片。原图仍在画板里。" : "未保存。请在系统设置中允许 Cove 添加照片。"
            return
        }
        do {
            // Use the original encoded resource, not the 1536 px display image.
            // Holding its bytes also survives a later result replacing the file.
            let original = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
            guard live, file(record.result) == url else { return }
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = "Cove-" + String(url.lastPathComponent.dropFirst("asset-".count))
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: original, options: options)
            }
            if live { savedPhoto = url }
        } catch {
            if live, file(record.result) == url { photoSaveError = "没能保存到相册，原图仍在画板里，可以再试。" }
        }
    }
    func send(_ url: URL) async {
        guard live, scope.online, let store, store.canSendMessages, !sending,
              file(record.result) == url, let mime = record.mime else { return }
        let conversation = store.activeConversationID
        sending = true; defer { sending = false }
        do {
            let bytes = try await Task.detached { try Data(contentsOf: url, options: .mappedIfSafe) }.value
            guard live, file(record.result) == url, store.activeConversationID == conversation, store.canSendMessages else { return }
            let ok = await store.boardSend(CoveBoardImage(mime: mime, data: bytes), conversation: conversation)
            guard live, file(record.result) == url, store.activeConversationID == conversation else { return }
            notice = ok ? "已加入当前聊天的发件箱。" : "未能发送到聊天。作品仍在画板中。"
        } catch { if live { notice = "原图暂时无法读取。" } }
    }
}

struct CoveImageBoardSheet: View {
    @ObservedObject var board: CoveImageBoardModel
    @ObservedObject var store: CoveStore

    var body: some View {
        Group {
            if let page = board.page, page.matches(store) {
                BoardForm(page: page, canSend: store.canSendMessages).id(ObjectIdentifier(page))
            } else { ProgressView("正在打开画板") }
        }
        .onChange(of: BoardScope(store), initial: true) { _, _ in board.refresh(store: store) }
    }
}

private struct BoardForm: View {
    @ObservedObject var page: BoardPage
    let canSend: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    private var inks: CoveAtelierInks { .init(scheme) }
    @State private var prompt: String
    @State private var photos: [PhotosPickerItem] = []
    @FocusState private var writing: Bool

    init(page: BoardPage, canSend: Bool) {
        self.page = page; self.canSend = canSend
        _prompt = State(initialValue: page.record.prompt)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    CoveAtelierType(text: "COVE  /  ATELIER").foregroundStyle(inks.blue).accessibilityHidden(true)
                    Text("画板").font(.system(.largeTitle, design: .serif).weight(.medium)).foregroundStyle(inks.ink)
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                Menu {
                    ForEach(page.choices) { item in
                        Button { page.select(item.id) } label: {
                            if item.id == page.record.model { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(page.choice?.title ?? page.record.model).font(.system(.subheadline, design: .monospaced)).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }.padding(.horizontal, 11).frame(minHeight: 44)
                        .background(inks.paper, in: Capsule()).overlay { Capsule().stroke(inks.rule, lineWidth: 0.75) }
                }.foregroundStyle(inks.ink).accessibilityLabel("生成模型").accessibilityValue(page.record.model).accessibilityIdentifier("board.model")
                Button { writing = false; dismiss() } label: {
                    Image(systemName: "chevron.down").font(.body.weight(.medium)).frame(width: 44, height: 44).contentShape(Rectangle())
                }.foregroundStyle(inks.ink).accessibilityLabel("收起画板").accessibilityIdentifier("board.collapse")
            }.padding(.leading, 22).padding(.trailing, 10).padding(.top, 18).padding(.bottom, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    canvas
                    if let url = page.file(page.record.result) {
                        resultActions(url)
                        if let error = page.photoSaveError {
                            Text(error).font(.footnote).accessibilityIdentifier("board.photoSaveError")
                        }
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("创作手记").font(.system(.headline, design: .serif))
                            Spacer()
                            referencePicker
                        }
                        if !page.record.referenceNames.isEmpty {
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 8) {
                                    ForEach(Array(page.record.referenceNames.enumerated()), id: \.element) { index, name in
                                        if let url = page.file(name) {
                                            BoardAnchorTile(url: url, number: index + 1) { page.removeRef(name) }
                                                .disabled(page.importing || page.running)
                                        }
                                    }
                                }.padding(.vertical, 2)
                            }
                        }
                        Rectangle().fill(inks.rule).frame(height: 0.75)
                        TextField("想画什么？也可以写下参考图要改的地方…", text: Binding(get: { prompt }, set: {
                            prompt = $0; page.type($0)
                        }), axis: .vertical)
                        .lineLimit(3...8).focused($writing).padding(.vertical, 6)
                        .accessibilityIdentifier("board.prompt")
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                        .background(inks.paper, in: RoundedRectangle(cornerRadius: 9))
                        .overlay { RoundedRectangle(cornerRadius: 9).stroke(inks.rule, lineWidth: 0.7).allowsHitTesting(false) }
                    if let hint {
                        Text(hint).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let notice = page.notice {
                        Text(notice).font(.callout).accessibilityLabel("画板提示：\(notice)")
                    }
                }.padding(.horizontal, 20).padding(.bottom, 12)
            }.scrollDismissesKeyboard(.interactively)
            HStack(spacing: 12) {
                HStack(spacing: 3) {
                    ForEach(0..<3) { n in Rectangle().fill([inks.blue, inks.coral, inks.ink][n]).frame(width: 9, height: 13) }
                }.accessibilityHidden(true)
                if page.running {
                    Button("暂停等待") { writing = false; page.pauseWaiting() }
                        .frame(minHeight: 44).accessibilityIdentifier("board.pause")
                } else {
                    Text(page.record.waitPaused == true ? "已暂停等待" : "COVE PRESS").font(.caption2).foregroundStyle(inks.quiet)
                }
                Spacer(minLength: 0)
                Button { footerTap() } label: {
                    HStack(spacing: 9) {
                        if page.running { ProgressView().controlSize(.small) }
                        else { Image(systemName: page.record.pending == nil ? "paintbrush.pointed.fill" : "arrow.clockwise") }
                        Text(page.running ? "回聊天等画" : (page.record.pending == nil ? "生成" : "查询原任务")).font(.headline)
                    }.padding(.horizontal, 19).frame(minHeight: 46)
                    .foregroundStyle(footerEnabled ? inks.paper : inks.quiet)
                    .background(footerEnabled ? inks.ink : inks.rule.opacity(0.60), in: Capsule())
                }.buttonStyle(.plain).disabled(!footerEnabled).accessibilityIdentifier("board.primary")
            }.padding(.horizontal, 22).padding(.vertical, 10)
        }
        .foregroundStyle(inks.ink).tint(inks.blue)
        .background(inks.desk.ignoresSafeArea()).presentationBackground(inks.desk)
        .task { await page.open() }
        .onChange(of: page.picture != nil && page.record.unread, initial: true) { _, visible in
            if visible { page.seen() }
        }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { await page.importRef(photos: items) }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { page.flush() } }
        .onDisappear {
            page.flush()
            #if DEBUG && targetEnvironment(simulator)
            if page.scope.fixture { page.fixtureCollapsed = true }
            #endif
        }
    }
    private var footerEnabled: Bool {
        if page.running { return true }
        #if DEBUG && targetEnvironment(simulator)
        if page.scope.fixture { return true }
        #endif
        if page.record.pending != nil { return page.scope.online }
        return page.ready && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private func footerTap() {
        writing = false
        if page.running { dismiss() }
        else if page.record.pending != nil { page.recover() }
        else {
            #if DEBUG && targetEnvironment(simulator)
            if page.scope.fixture { page.startFixture(); return }
            #endif
            page.generate()
        }
    }
    private var hint: String? {
        if page.record.waitPaused == true { return "已暂停等待。服务端可能仍在出图；点「查询原任务」取回同一张图，不会重新生成。" }
        if page.running { return page.stage.rawValue + "。暂停只停止本机等待，已提交的请求可能仍会计费。" }
        #if DEBUG && targetEnvironment(simulator)
        if page.scope.fixture { return "界面测试 · 仅使用本地样图，不调用绘图服务。" }
        #endif
        if !page.scope.online {
            return page.scope.preview ? "预览模式不会生成图片。可以选择模型、写草稿和添加参考图。" :
                "尚未连接生成服务。可以先在本机准备草稿。"
        }
        if page.record.pending != nil && !page.running { return "有一项尚未取回的任务。查询不会重新提交。" }
        if page.choice?.available != true { return "绘图模型尚未接入，草稿会留在这里。" }
        if !page.record.referenceNames.isEmpty && page.choice?.reference != true { return "此模型只支持文字。请移除参考图或更换模型。" }
        return nil
    }
    private var canvas: some View {
        ZStack(alignment: .leading) {
            CovePrintPlate(inks: inks, shell: page.picture == nil && !typeSize.isAccessibilitySize)
            if let image = page.picture {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity).padding(16)
                    .accessibilityLabel("生成的作品").accessibilityHidden(false).accessibilityIdentifier("board.artwork")
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    CoveAtelierType(text: "PROOF SHEET").foregroundStyle(inks.blue).accessibilityHidden(true)
                    Text(page.running ? page.stage.rawValue : (page.record.waitPaused == true ? "已暂停等待" : "空白画纸")).font(.system(.title, design: .serif)).foregroundStyle(inks.ink)
                    Text(page.running ? "可以收起画板，也可以暂停等待。" : (page.record.pending != nil ? "随时查询原任务。" : "从一行字开始。")).font(.subheadline).foregroundStyle(inks.quiet)
                }.padding(24)
            }
        }.frame(maxWidth: .infinity)
            .frame(minHeight: page.picture == nil ? 165 : 280, maxHeight: page.picture == nil ? 200 : 360)
            .background(inks.paper).overlay { Rectangle().strokeBorder(inks.rule, lineWidth: 0.75).allowsHitTesting(false) }
            .shadow(color: Color.black.opacity(0.045), radius: 3, y: 2)
    }
    private func resultActions(_ url: URL) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { actions(url) }
            VStack(alignment: .leading) { actions(url) }
        }.buttonStyle(.bordered).font(.subheadline)
    }
    @ViewBuilder private func actions(_ url: URL) -> some View {
        Button(page.savedPhoto == url ? "已保存到相册" : (page.savingPhoto ? "正在保存…" : "保存到相册"),
               systemImage: page.savedPhoto == url ? "checkmark" : "square.and.arrow.down") {
            Task { await page.saveToPhotos(url) }
        }.disabled(page.savingPhoto || page.savedPhoto == url).accessibilityIdentifier("board.saveToPhotos")
        Button("继续编辑", systemImage: "pencil") { Task { await page.importRef(result: url) } }
            .disabled(page.importing || page.running)
        Menu {
            Button("发到当前聊天", systemImage: "paperplane") { Task { await page.send(url) } }
                .disabled(!canSend || page.sending || !page.scope.online)
        } label: { Image(systemName: "ellipsis") }.accessibilityLabel("作品操作")
    }
    private var referencePicker: some View {
        HStack(spacing: 6) {
            let count = page.record.referenceNames.count
            PhotosPicker(selection: $photos, maxSelectionCount: nil, selectionBehavior: .ordered, matching: .images) {
                Label(count == 0 ? "添加参考图" : "添加参考图（\(count)）", systemImage: "photo.badge.plus")
                    .frame(minHeight: 44)
            }.disabled(page.importing || page.running).accessibilityIdentifier("board.addReferences")
            if page.importing { ProgressView().controlSize(.small) }
        }.font(.subheadline)
    }
}

private struct BoardAnchorTile: View {
    let url: URL, number: Int
    let remove: () -> Void
    @State private var thumbnail: CGImage?
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let thumbnail { Image(decorative: thumbnail, scale: 1).resizable().scaledToFill() }
                else { Image(systemName: "photo") }
            }.frame(width: 72, height: 64).clipShape(RoundedRectangle(cornerRadius: 8))
            Button(action: remove) {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                    .padding(4).frame(width: 44, height: 44, alignment: .topTrailing).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("移除第 \(number) 张参考图").accessibilityIdentifier("board.removeRef.\(number)")
        }
        .task(id: url) {
            let image = try? await Task.detached { try BoardMedia.preview(url, pixels: 160) }.value
            if !Task.isCancelled { thumbnail = image }
        }.onDisappear { thumbnail = nil }
    }
}
