import AppKit
import os
import Foundation
import Testing
@testable import SagoDrop

@MainActor
@Test func unrelatedDisclosureCannotAuthorizeLegacyJobs() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let source = root.appending(path: "private.png")
    try Data("private".utf8).write(to: source)
    let job = try store.stage(source, filename: "private.png", baseURL: URL(string: "https://media.example.test")!)

    let first = UploadModel(pendingUploads: store, disclosureDefaults: defaults, api: MediaAPI(uploadToken: { nil }))
    first.pasteboard = NSPasteboard.withUniqueName()
    defer { first.pasteboard.releaseGlobally() }
    first.onReviewPendingUploads = { _ in [] }
    first.resumePendingUploads()
    #expect(try store.all().first?.publicUploadApproved == false)
    PublicUploadDisclosure.accept(in: defaults)

    let relaunched = UploadModel(pendingUploads: store, disclosureDefaults: defaults, api: MediaAPI(uploadToken: { nil }))
    relaunched.pasteboard = NSPasteboard.withUniqueName()
    defer { relaunched.pasteboard.releaseGlobally() }
    relaunched.onReviewPendingUploads = { _ in Issue.record("Declined files must stay paused"); return [] }
    relaunched.resumePendingUploads()
    #expect(!relaunched.isUploading)
    #expect(try store.all().map(\.id) == [job.id])
}

private final class RecoveryTransport: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: [String]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let lookup = request.httpMethod == "GET"
        let id = lookup ? request.url?.lastPathComponent : request.value(forHTTPHeaderField: "Idempotency-Key")
        Self.requests.withLock { $0.append("\(request.httpMethod ?? "?") \(id ?? "?")") }
        // Force the upload path, then leave the job pending without touching the clipboard.
        let response = HTTPURLResponse(url: request.url!, statusCode: lookup ? 404 : 403,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test func recoverySendsOnlySelectedIDsAndRestoresChoicesAcrossRelaunch() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let source = root.appending(path: "same-name.png")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RecoveryTransport.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let api = MediaAPI(baseURL: URL(string: "https://mock.invalid")!, session: session, uploadToken: { "fixture" })

    func stage(_ contents: String) throws -> PendingUpload {
        try Data(contents.utf8).write(to: source)
        return try store.stage(source, filename: source.lastPathComponent, baseURL: api.baseURL)
    }
    let declined = try stage("private")
    let selected = try stage("share")

    func resume(review: (([PendingUpload]) -> Set<String>)?) async throws {
        let model = UploadModel(pendingUploads: PendingUploadStore(directory: store.directory), api: api)
        model.pasteboard = NSPasteboard.withUniqueName()
        defer { model.pasteboard.releaseGlobally() }
        model.onReviewPendingUploads = review
        RecoveryTransport.requests.withLock { $0.removeAll() }
        model.resumePendingUploads()
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isUploading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!model.isUploading)
        #expect(RecoveryTransport.requests.withLock { $0 } == ["GET \(selected.id)", "POST \(selected.id)"])
    }

    try await resume { jobs in
        #expect(Set(jobs.map(\.id)) == [declined.id, selected.id])
        return [selected.id]
    }
    let added = try stage("later")
    try FileManager.default.removeItem(at: source)
    try await resume(review: nil)
    let unreviewed = try #require(store.all().first { $0.id == added.id })
    #expect(unreviewed.publicUploadApproved == nil)
    #expect(try Data(contentsOf: unreviewed.fileURL) == Data("later".utf8))
    try await resume { jobs in
        #expect(jobs.map(\.id) == [added.id])
        return []
    }
    try await resume { _ in
        Issue.record("Saved decisions should not prompt again on launch")
        return []
    }
    let jobs = try store.all()
    #expect(Set(jobs.filter { $0.publicUploadApproved == false }.map(\.id)) == [declined.id, added.id])
    #expect(jobs.filter { $0.publicUploadApproved == true }.map(\.id) == [selected.id])

    try Data("{".utf8).write(to: store.directory.appending(path: "recovery-choices.json"), options: .atomic)
    let restored = try store.all()
    #expect(restored.count == 3)
    #expect(restored.allSatisfy { $0.publicUploadApproved == nil })
}

@MainActor
@Test func interruptedReviewDoesNotInheritGlobalConsent() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    PublicUploadDisclosure.accept(in: defaults)
    let root = FileManager.default.temporaryDirectory.appending(path: suite)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let source = root.appending(path: "private.png")
    try Data("private".utf8).write(to: source)
    let job = try store.stage(source, filename: "private.png", baseURL: URL(string: "https://media.example.test")!)
    let second = try store.stage(source, filename: "second.png", baseURL: URL(string: "https://media.example.test")!)
    let manifest = second.fileURL.deletingLastPathComponent().appending(path: "job.json")
    let original = try Data(contentsOf: manifest)
    let model = UploadModel(pendingUploads: store, disclosureDefaults: defaults, api: MediaAPI(uploadToken: { nil }))
    model.pasteboard = NSPasteboard.withUniqueName()
    defer { model.pasteboard.releaseGlobally() }
    model.onReviewPendingUploads = { _ in
        // The job disappears while the dialog is open.
        try? FileManager.default.removeItem(at: manifest)
        return [job.id, second.id]
    }
    model.resumePendingUploads()
    #expect(!model.isUploading)
    #expect(!FileManager.default.fileExists(atPath: manifest.path))
    #expect(try store.all().first?.publicUploadApproved == nil)

    try original.write(to: manifest, options: .atomic)
    let relaunched = UploadModel(pendingUploads: store, disclosureDefaults: defaults, api: MediaAPI(uploadToken: { nil }))
    relaunched.pasteboard = NSPasteboard.withUniqueName()
    defer { relaunched.pasteboard.releaseGlobally() }
    relaunched.resumePendingUploads()
    #expect(!relaunched.isUploading)
    #expect(try store.all().first?.publicUploadApproved == nil)
}

@MainActor
@Test func recoveryRechecksCredentialsExpiryAndUnreadableChoices() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let source = root.appending(path: "private.png")
    try Data("private".utf8).write(to: source)
    let first = MediaAPI(uploadToken: { "first-fixture" })
    let second = MediaAPI(uploadToken: { "second-fixture" })
    let job = try store.stage(source, filename: "private.png", baseURL: first.baseURL,
                              publicUploadApproved: true, approvalScope: first.approvalScope)
    let expiry = job.createdAt.addingTimeInterval(7 * 86400)
    #expect(job.canResume(scope: first.approvalScope, now: expiry.addingTimeInterval(-1)))
    #expect(!job.canResume(scope: first.approvalScope, now: expiry))
    #expect(!job.canResume(scope: second.approvalScope))
    // Time passed while earlier jobs were being processed.
    #expect(throws: MediaError.self) {
        try MediaAPI.validateResubmission(job, reviewed: false, now: expiry)
    }
    try MediaAPI.validateResubmission(job, reviewed: true, now: expiry)
    let model = UploadModel(pendingUploads: store, api: second)
    model.pasteboard = NSPasteboard.withUniqueName()
    defer { model.pasteboard.releaseGlobally() }
    var reviewed: [String] = []
    model.onReviewPendingUploads = { reviewed = $0.map(\.id); return [] }
    model.resumePendingUploads()
    #expect(reviewed == [job.id])
    #expect(!model.isUploading)
    #expect(try store.all().first?.publicUploadApproved == false)
    let ledger = store.directory.appending(path: "recovery-choices.json")
    try FileManager.default.removeItem(at: ledger)
    let missing = try #require(store.all().first)
    #expect(!missing.canResume(scope: first.approvalScope))
    try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
    let restored = try #require(store.all().first)
    #expect(!restored.canResume(scope: first.approvalScope))
    #expect(try Data(contentsOf: restored.fileURL) == Data("private".utf8))
}

@MainActor
@Test func partialLinksOnlyRestoreCompletedItemsForTheSameSignIn() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = PendingUploadStore(directory: root)
    let api = MediaAPI(uploadToken: { "first-fixture" })
    let model = UploadModel(pendingUploads: store, api: api)
    for name in ["a", "b", "older-link-copied-during-upload"] {
        model.remember(UploadResult(url: name, markdown: name, previewUrl: nil))
    }
    model.savePartialLinks(["a", "b"], scope: api.approvalScope)
    let file = root.appending(path: "partial-links.json")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    let switched = UploadModel(pendingUploads: store, api: MediaAPI(uploadToken: { "other-fixture" }))
    switched.restorePartialLinks()
    #expect(switched.recent.isEmpty)
    let restored = UploadModel(pendingUploads: store, api: api)
    restored.restorePartialLinks()
    #expect(restored.recent.map(\.url) == ["b", "a"])
    restored.restorePartialLinks(now: Date().addingTimeInterval(8 * 86400))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    try Data("{".utf8).write(to: file)
    restored.restorePartialLinks()
    #expect(!FileManager.default.fileExists(atPath: file.path))
    try restored.clearPartialLinks()
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    #expect(throws: POSIXError.self) { try restored.clearPartialLinks() }
    #expect(FileManager.default.fileExists(atPath: file.path))
}

private final class ReadyRecoveryTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if request.httpMethod == "GET" {
            let result = #"{"id":"\#(url.lastPathComponent)","status":"ready","result":{"url":"https://mock.invalid/\#(url.lastPathComponent).png","markdown":"file"}}"#
            client?.urlProtocol(self, didLoad: Data(result.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test func recoveryPreservesPriorCopiesUnlessSharingWasRequestedAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appending(path: "file.png")
    try Data("fixture".utf8).write(to: source)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ReadyRecoveryTransport.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let api = MediaAPI(baseURL: URL(string: "https://mock.invalid")!, session: session, uploadToken: { "fixture" })

    enum Mode { case automatic, retry, review, empty, changed, retryChanged, batch, saveFailure }
    for mode in [Mode.automatic, .retry, .review, .empty, .changed, .retryChanged, .batch, .saveFailure] {
        let store = PendingUploadStore(directory: root.appending(path: "pending-\(mode)"))
        let job = try store.stage(source, filename: "file.png", baseURL: api.baseURL,
                                  publicUploadApproved: mode == .review ? nil : true, approvalScope: api.approvalScope)
        var expected = Set(["https://mock.invalid/\(job.id).png"])
        if mode == .batch {
            for _ in 1...5 {
                let extra = try store.stage(source, filename: "file.png", baseURL: api.baseURL,
                                            publicUploadApproved: true, approvalScope: api.approvalScope)
                expected.insert("https://mock.invalid/\(extra.id).png")
            }
        }
        let model = UploadModel(pendingUploads: store, api: api)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.pasteboard = board
        let retry = mode == .retry || mode == .retryChanged || mode == .saveFailure
        let changed = mode == .changed || mode == .retryChanged || mode == .saveFailure
        if mode == .saveFailure {
            try FileManager.default.createDirectory(at: store.directory.appending(path: "recovered-links.json"),
                                                    withIntermediateDirectories: false)
        }
        if mode != .empty && !changed {
            try #require(board.setString("copied while closed", forType: .string))
        }
        let version = board.changeCount
        var states: [MenuBarState] = []
        model.onMenuBarStateChange = { states.append($0) }
        model.onReviewPendingUploads = { _ in [job.id] }
        model.resumePendingUploads(userInitiated: retry)
        if changed { try #require(board.setString("newer", forType: .string)) }
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isUploading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!model.isUploading)
        if mode == .saveFailure {
            #expect(try store.all().map(\.id) == [job.id])
            #expect(board.string(forType: .string) == "newer")
            #expect(states.last == .failure)
            continue
        }
        #expect(try store.all().isEmpty)
        #expect(Set(model.recentLinks) == expected)
        if mode == .automatic || changed || mode == .batch {
            if !changed { #expect(board.changeCount == version) }
            #expect(board.string(forType: .string) == (changed ? "newer" : "copied while closed"))
            #expect(!states.contains(.success))
            #expect(states.last == .idle)
            let other = UploadModel(pendingUploads: store, api: MediaAPI(uploadToken: { "other" }))
            other.restoreRecoveredLinks()
            #expect(other.recentLinks.isEmpty)
            let relaunched = UploadModel(pendingUploads: store, api: api)
            relaunched.pasteboard = board
            relaunched.restoreRecoveredLinks()
            #expect(Set(relaunched.recentLinks) == expected)
            for link in expected {
                relaunched.copyRecentLink(link)
                #expect(board.string(forType: .string) == link)
            }
            let delivered = UploadModel(pendingUploads: store, api: api)
            delivered.restoreRecoveredLinks()
            #expect(delivered.recentLinks.isEmpty)
        } else {
            #expect(states.last == .success)
            #expect(board.string(forType: .string) == "https://mock.invalid/\(job.id).png")
        }
    }
}

@MainActor
@Test func recoveredLinksExpireIndividuallyAndStopAtCapacity() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = PendingUploadStore(directory: root)
    let api = MediaAPI(uploadToken: { "fixture" })
    let model = UploadModel(pendingUploads: store, api: api)
    let now = Date()
    try model.saveRecoveredLink("old", scope: api.approvalScope, now: now.addingTimeInterval(-6 * 86400))
    for i in 1...49 {
        try model.saveRecoveredLink("link-\(i)", scope: api.approvalScope, now: now)
    }
    let file = root.appending(path: "recovered-links.json")
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attrs[.posixPermissions] as? Int == 0o600)
    #expect(throws: MediaError.self) { try model.saveRecoveredLink("extra", scope: api.approvalScope, now: now) }
    model.restoreRecoveredLinks(now: now.addingTimeInterval(86400))
    #expect(model.recentLinks.count == 49)
    #expect(!model.recentLinks.contains("old"))
    model.restoreRecoveredLinks(now: now.addingTimeInterval(7 * 86400))
    #expect(model.recentLinks.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

private final class LostAcknowledgementTransport: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: [String]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let method = request.httpMethod!
        let id = request.value(forHTTPHeaderField: "Idempotency-Key") ?? url.lastPathComponent
        let accepted = Self.requests.withLock { log in
            log.append("\(method) \(id)")
            return log.contains("POST \(id)")
        }
        if method == "POST" {
            // The server committed the job before the connection dropped.
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let status = method == "HEAD" || accepted ? 200 : 404
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if method == "GET" && accepted {
            let body = #"{"id":"\#(id)","status":"ready","result":{"url":"https://mock.invalid/\#(id).png","markdown":"file"}}"#
            client?.urlProtocol(self, didLoad: Data(body.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test func retryRecoversAcknowledgedLinkAfterClipboardChangeAndPartialFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appending(path: "file.png")
    try Data("fixture".utf8).write(to: source)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [LostAcknowledgementTransport.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let api = MediaAPI(baseURL: URL(string: "https://mock.invalid")!, session: session, uploadToken: { "fixture" })
    let store = PendingUploadStore(directory: root.appending(path: "pending"))
    let job = try store.stage(source, filename: "file.png", baseURL: api.baseURL,
                              publicUploadApproved: true, approvalScope: api.approvalScope)
    let blocked = try store.stage(source, filename: "other.png", baseURL: URL(string: "https://other.invalid")!,
                                  publicUploadApproved: true, approvalScope: api.approvalScope)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let model = UploadModel(pendingUploads: store, api: api)
    model.pasteboard = board
    LostAcknowledgementTransport.requests.withLock { $0.removeAll() }
    model.resumePendingUploads(userInitiated: true)
    board.clearContents()
    try #require(board.setString("newer", forType: .string))
    let version = board.changeCount
    let deadline = ContinuousClock.now + .seconds(10)
    while model.isUploading && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!model.isUploading)
    #expect(LostAcknowledgementTransport.requests.withLock { $0 } == [
        "GET \(job.id)", "POST \(job.id)", "GET \(job.id)", "HEAD \(job.id).png"
    ])
    #expect(board.changeCount == version)
    #expect(board.string(forType: .string) == "newer")
    #expect(try store.all().map(\.id) == [blocked.id])
    let link = "https://mock.invalid/\(job.id).png"
    #expect(model.recentLinks == [link])
    let switched = UploadModel(pendingUploads: store, api: MediaAPI(uploadToken: { "other" }))
    switched.restoreRecoveredLinks()
    #expect(switched.recentLinks.isEmpty)
    let relaunched = UploadModel(pendingUploads: store, api: api)
    relaunched.restoreRecoveredLinks()
    #expect(relaunched.recentLinks == [link])
}
