import AppKit
import CryptoKit
import Foundation
import Testing
@testable import SagoDrop

@Test func preservesPreparedBytesAndUploadIdentityAcrossRestarts() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appending(path: "recording.mp4")
    let data = Data("prepared video".utf8)
    try data.write(to: source)
    let directory = folder.appending(path: "pending")
    let store = PendingUploadStore(directory: directory)
    let pending = try store.stage(source, filename: "Original.mov", baseURL: URL(string: "https://media.example.test")!)
    try FileManager.default.removeItem(at: source)

    let restored = try #require(PendingUploadStore(directory: directory).all().first)
    #expect(restored.id == pending.id)
    #expect(restored.filename == "Original.mov")
    #expect(try Data(contentsOf: restored.fileURL) == data)
    #expect(restored.sha256 == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    try store.remove(restored)
    #expect(try store.all().isEmpty)
}

@Test func failedStagingDoesNotLeaveAPendingJob() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = PendingUploadStore(directory: directory)
    #expect(throws: (any Error).self) {
        try store.stage(directory.appending(path: "missing.png"), filename: "missing.png", baseURL: URL(string: "https://media.example.test")!)
    }
    #expect(try store.all().isEmpty)
}

@Test func buildsExactApiPathsWithoutDirectorySlashes() {
    for origin in ["https://media.example.test", "https://media.example.test/"] {
        let api = MediaAPI(baseURL: URL(string: origin)!)
        #expect(api.endpoint("/v1/upload-jobs").absoluteString == "https://media.example.test/v1/upload-jobs")
        #expect(api.endpoint("v1/upload-jobs/123").path == "/v1/upload-jobs/123")
        #expect(!api.endpoint("v1/upload-jobs").hasDirectoryPath)
    }
}

@MainActor
@Test func decliningPublicUploadOnRestoreLeavesTheQueueUntouched() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory.appending(path: suite)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "private.png")
    try Data("private".utf8).write(to: source)
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let job = try store.stage(source, filename: "private.png", baseURL: URL(string: "https://media.example.test")!)
    let model = UploadModel(pendingUploads: store, disclosureDefaults: defaults, api: MediaAPI(uploadToken: { nil }))
    model.pasteboard = NSPasteboard.withUniqueName()
    defer { model.pasteboard.releaseGlobally() }
    var prompts: [Int] = []
    model.onReviewPendingUploads = { jobs in
        prompts.append(jobs.count)
        return []
    }

    model.resumePendingUploads()
    model.resumePendingUploads(includeDeclined: true)

    #expect(prompts == [1, 1])
    #expect(!model.isUploading)
    #expect(!PublicUploadDisclosure.isAccepted(in: defaults))
    #expect(try store.all().map(\.id) == [job.id])
}

@Test func malformedManifestDoesNotBlockValidPendingUploads() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let damaged = store.directory.appending(path: "damaged")
    try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
    let manifest = damaged.appending(path: "job.json")
    let truncated = Data("{".utf8)
    try truncated.write(to: manifest)
    let source = root.appending(path: "valid.png")
    try Data("valid".utf8).write(to: source)
    let job = try store.stage(source, filename: "valid.png", baseURL: URL(string: "https://media.example.test")!)

    #expect(try store.all().map(\.id) == [job.id])
    try store.remove(job)
    #expect(throws: DecodingError.self) { try store.all() }
    #expect(try Data(contentsOf: manifest) == truncated)
}

@MainActor
@Test func recentUploadsKeepTheFiveNewestLinksIncludingDuplicates() {
    let model = UploadModel()
    for link in ["a", "b", "c", "d", "e", "e", "f"] {
        model.remember(UploadResult(url: link, markdown: link, previewUrl: nil))
    }
    #expect(model.recent.map(\.url) == ["f", "e", "e", "d", "c"])
}

@Test func pendingMenuMatchesRestoreAcrossDamagedAndUnreadableJobs() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    #expect(try !store.hasUploads())
    let damaged = store.directory.appending(path: "partial")
    try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
    #expect(try !store.hasUploads())
    let manifest = damaged.appending(path: "job.json")
    try Data("{".utf8).write(to: manifest)
    #expect(throws: DecodingError.self) { try store.hasUploads() }

    let source = root.appending(path: "valid.png")
    try Data("valid".utf8).write(to: source)
    let job = try store.stage(source, filename: "valid.png", baseURL: URL(string: "https://media.example.test")!)
    #expect(try store.hasUploads())
    #expect(try store.all().map(\.id) == [job.id])
    try FileManager.default.removeItem(at: manifest)
    try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
    #expect(throws: CocoaError.self) { try store.hasUploads() }
    #expect(throws: CocoaError.self) { try store.all() }
}

@MainActor
@Test func retryMenuTracksManifestPublicationRepairAndRemoval() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let model = UploadModel(pendingUploads: store)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appending(path: "photo.png")
    try Data("photo".utf8).write(to: source)
    let job = try store.stage(source, filename: "photo.png", baseURL: URL(string: "https://media.example.test")!)
    let manifest = job.fileURL.deletingLastPathComponent().appending(path: "job.json")
    let data = try Data(contentsOf: manifest)
    try FileManager.default.removeItem(at: manifest)

    #expect(!model.hasPendingUploads)
    try data.write(to: manifest, options: .atomic)
    #expect(model.hasPendingUploads)
    try data.prefix(data.count / 2).write(to: manifest, options: .atomic)
    #expect(!model.hasPendingUploads)
    try data.write(to: manifest, options: .atomic)
    #expect(model.hasPendingUploads)
    try store.remove(job)
    #expect(!model.hasPendingUploads)
}

@Test func submissionPreservesSafeNamesAndReplacesUnsafeHeaders() {
    let now = Date()
    func job(_ name: String) -> PendingUpload {
        PendingUpload(id: "fixture", fileURL: URL(fileURLWithPath: "/tmp").appending(path: name),
                      filename: name, sha256: "digest", baseURL: URL(string: "https://example.invalid")!,
                      createdAt: now)
    }
    let boundary = String(repeating: "a", count: 236) + ".png"
    #expect(MediaAPI.submissionName(for: job(boundary)) == boundary)
    for name in ["a" + boundary, "照片.png", "a\nb.png"] {
        #expect(MediaAPI.submissionName(for: job(name)) == "fixture.png")
    }
}

private final class ReceivingFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"id":"fixture","status":"receiving"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test(.timeLimit(.minutes(1))) func receivingTimeoutIsRetryable() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ReceivingFixture.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let api = MediaAPI(baseURL: URL(string: "https://example.invalid")!, session: session, uploadToken: { "fixture" })
    let job = PendingUpload(id: "fixture", fileURL: URL(fileURLWithPath: "/fixture.png"),
                            filename: "fixture.png", sha256: "digest", baseURL: api.baseURL, createdAt: Date(), approvalScope: api.approvalScope)
    do {
        _ = try await api.finish(job, receivingTimeout: .zero) { _ in }
        Issue.record("Receiving must not complete the job")
    } catch MediaError.message(let message) {
        #expect(message.contains("Retry Pending Uploads"))
    }
}

@Test func interruptedStagingIsInvisibleAndOnlyAbandonedScratchFoldersExpire() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = PendingUploadStore(directory: root)
    let scratch = root.appending(path: ".staging-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let source = root.appending(path: "source.png")
    try Data("original".utf8).write(to: source)
    try Data("{".utf8).write(to: scratch.appending(path: "job.json"))
    #expect(try !store.hasUploads())
    let job = try store.stage(source, filename: "source.png", baseURL: URL(string: "https://example.invalid")!)
    store.cleanUpInterruptedStaging()
    #expect(FileManager.default.fileExists(atPath: scratch.path))
    store.cleanUpInterruptedStaging(now: Date().addingTimeInterval(2 * 86400))
    #expect(!FileManager.default.fileExists(atPath: scratch.path))
    #expect(try store.all() == [job])
    #expect(try Data(contentsOf: job.fileURL) == Data("original".utf8))
}
