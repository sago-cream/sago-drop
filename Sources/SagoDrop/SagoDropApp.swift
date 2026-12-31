import AppKit
import Darwin
import Security
import SwiftUI
import UniformTypeIdentifiers

#if DEBUG
func smokeLog(_ message: String) {
    guard ProcessInfo.processInfo.environment["SAGO_MEDIA_SMOKE_LOG"] == "1" else { return }
    FileHandle.standardError.write(Data("SMOKE \(message)\n".utf8))
}
#endif

@main
struct SagoDropApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: SagoDropAppDelegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class SagoDropAppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?

    private weak var uploadModel: UploadModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard uploadModel?.isSharing == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit while sharing is in progress?"
        alert.informativeText = "Files that haven’t been queued yet will need to be selected again."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Quit Anyway")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.applicationIconImage = AppResources.appIcon
        let store = PendingUploadStore()
        store.cleanUpInterruptedStaging()
        let model = UploadModel(pendingUploads: store)
        uploadModel = model
#if DEBUG
        if ProcessInfo.processInfo.environment["SAGO_MEDIA_SMOKE_FILE"] != nil {
            model.pasteboard = NSPasteboard.withUniqueName()
        } else {
            model.cleanUpDiscordCache()
        }
#else
        model.cleanUpDiscordCache()
#endif
        menuBarController = MenuBarController(model: model)
        model.restorePartialLinks()
        model.restoreRecoveredLinks()
        model.resumePendingUploads()
#if DEBUG
        if let testFile = ProcessInfo.processInfo.environment["SAGO_MEDIA_SMOKE_FILE"] {
            model.onSmokeTestComplete = { [weak model] succeeded in
                smokeLog("complete success=\(succeeded)")
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    model?.pasteboard.releaseGlobally()
                    NSApplication.shared.terminate(nil)
                }
            }
            Task { @MainActor in model.upload([URL(fileURLWithPath: testFile)]) }
        }
#endif
    }
}

struct UploadResult: Decodable {
    let url: String
    let markdown: String
    let previewUrl: String?
}

struct StatusNotice: Equatable {
    let text: String
    let canBeSuppressed: Bool

    static func completion(_ text: String) -> Self {
        Self(text: text, canBeSuppressed: true)
    }

    static func attention(_ text: String) -> Self {
        Self(text: text, canBeSuppressed: false)
    }
}

enum PublicUploadDisclosure {
    private static let acceptedKey = "acceptedPublicUploadDisclosure"

    static func isAccepted(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: acceptedKey)
    }

    static func accept(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: acceptedKey)
    }
}

struct ShareSelection: Equatable {
    let url: URL
    private let modified: Date
    private let size: UInt64
    private let fileNumber: UInt64

    init(_ url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let date = attrs[.modificationDate] as? Date,
              let bytes = attrs[.size] as? NSNumber,
              let number = attrs[.systemFileNumber] as? NSNumber else {
            throw MediaError.message("Choose regular media files to share.")
        }
        self.url = url
        modified = date
        size = bytes.uint64Value
        fileNumber = number.uint64Value
    }

    func validate() throws {
        guard try self == ShareSelection(url) else {
            throw MediaError.message("\(url.lastPathComponent) changed after selection. Select it again to share.")
        }
    }
}

enum UploadProgressUpdate {
    case transferring(Double)
    case processing
}

@MainActor
final class UploadModel {
    private static let discordUploadLimitKey = "discordUploadLimit"

    lazy var pasteboard: NSPasteboard = .general
    var isUploading = false
    private var signingIn = false
    var isSharing: Bool { isUploading && !signingIn }
    private var replacingApp = false
    var isBusy: Bool { isUploading || replacingApp }

    func withAppReplacement(_ install: @MainActor () async throws -> Void) async throws {
        guard !isBusy else {
            throw MediaError.message("Sharing is in progress. Choose Update Available again when sharing finishes.")
        }
        replacingApp = true
        defer { replacingApp = false }
        try await install()
    }

    private(set) var recent: [UploadResult] = []
    var onMenuBarStateChange: ((MenuBarState) -> Void)?
    var onStatus: ((StatusNotice) -> Void)?
    var onPublicUploadDisclosure: ((Int) -> Bool)?
    var onReviewPendingUploads: (([PendingUpload]) -> Set<String>)?
    var isSignedIn: Bool { (try? Keychain.load()) != nil }
    var discordUploadLimit: DiscordUploadLimit {
        get {
            let stored = UserDefaults.standard.object(forKey: Self.discordUploadLimitKey) as? NSNumber
            return stored.flatMap { DiscordUploadLimit(rawValue: $0.int64Value) } ?? .free
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Self.discordUploadLimitKey) }
    }
    var onUploadProgressChange: ((UploadProgressUpdate?) -> Void)?
#if DEBUG
    var onSmokeTestComplete: ((Bool) -> Void)?
#endif
    private let api: MediaAPI
    private let pendingUploads: PendingUploadStore
    private let disclosureDefaults: UserDefaults

    init(pendingUploads: PendingUploadStore = PendingUploadStore(), disclosureDefaults: UserDefaults = .standard, api: MediaAPI = MediaAPI()) {
        self.api = api
        self.pendingUploads = pendingUploads
        self.disclosureDefaults = disclosureDefaults
    }

    var hasPendingUploads: Bool { (try? pendingUploads.hasUploads()) == true }
    var onUpdateRequired: (() -> Void)?
    private let supportedExtensions = Set(["gif", "jpeg", "jpg", "mov", "mp4", "png", "webp"])
    private var processingStartedAt: Date?

    func accepts(_ urls: [URL]) -> Bool {
        !isBusy && !urls.isEmpty && urls.allSatisfy {
            $0.isFileURL && supportedExtensions.contains($0.pathExtension.lowercased())
        }
    }

    func chooseFiles() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose images or videos to share"
        panel.prompt = "Share"
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    func uploadCopiedFiles() {
        guard !isBusy else { return }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [NSURL])?
            .map { $0 as URL } ?? []
        guard !urls.isEmpty else {
            reportAttention("Copy a supported file first")
            NSSound.beep()
            return
        }
        upload(urls)
    }

    func downloadClipboard() {
        guard !isBusy else { return }
        do {
            guard let url = try ClipboardFile.create() else {
                reportAttention("Clipboard is empty or unsupported")
                NSSound.beep()
                return
            }
            report("Saved \(url.lastPathComponent) to Downloads")
        } catch {
            reportAttention("Couldn’t save to Downloads")
            NSSound.beep()
        }
    }

    func upload(_ urls: [URL]) {
        guard !isBusy else { return }
        guard accepts(urls) else {
            reportAttention("Nothing was shared. Choose only PNG, JPEG, GIF, WebP, MOV, or MP4 files.")
            NSSound.beep()
            return
        }
        let selections: [ShareSelection]
        do { selections = try urls.map(ShareSelection.init) }
        catch { reportAttention(error.localizedDescription); return }
        isUploading = true
        var clipboardVersion = pasteboard.changeCount
        var bypassDiscordRouting = false
#if DEBUG
        bypassDiscordRouting = ProcessInfo.processInfo.environment["SAGO_MEDIA_SMOKE_FILE"] != nil
#endif
        Task {
            if !bypassDiscordRouting, urls.count > 1,
               !confirmPublicUpload(fileCount: urls.count) {
                cancelUpload()
                return
            }
            if !bypassDiscordRouting, urls.count == 1 {
                let sourceURL = urls[0]
                cleanUpDiscordCache()
                if MediaPreparation.isVideo(sourceURL) {
                    onMenuBarStateChange?(.converting)
                }
                if let prepared = try? await MediaPreparation.prepareForDiscord(
                    sourceURL,
                    maximumBytes: discordUploadLimit.rawValue
                ) {
                    do {
                        try selections[0].validate()
                        guard pasteboard.changeCount == clipboardVersion else {
                            throw MediaError.message("The clipboard changed. Share the attachment again to copy it.")
                        }
                        try copyFile(prepared.url)
                        isUploading = false
                        let status = prepared.wasCompressed
                            ? "Compressed and copied \(sourceURL.lastPathComponent) for Discord"
                            : "Copied \(sourceURL.lastPathComponent) for Discord"
                        report(status)
                        onMenuBarStateChange?(.success)
                        return
                    } catch {
                        isUploading = false
                        reportAttention(error.localizedDescription)
                        onMenuBarStateChange?(.failure)
                        NSSound.beep()
                        return
                    }
                }
                guard confirmPublicUpload(fileCount: 1) else {
                    cancelUpload()
                    return
                }
            }

            let scope = api.approvalScope
            var completed: [String] = []
            var needsUpdate = false
            var completionStatus: String?
            var failureStatus: String?
            for selection in selections {
                let url = selection.url
                do {
                    try selection.validate()
                    let isVideo = MediaPreparation.isVideo(url)
                    onMenuBarStateChange?(isVideo ? .converting : .uploading)
                    let prepared = try await MediaPreparation.prepare(url)
                    defer { prepared.cleanUp() }
                    try selection.validate()
                    onMenuBarStateChange?(.uploading)
                    processingStartedAt = nil
                    onUploadProgressChange?(.transferring(0))
                    let pending = try pendingUploads.stage(
                        prepared.url, filename: url.lastPathComponent, baseURL: api.baseURL, publicUploadApproved: true, approvalScope: scope, validateSource: selection.validate
                    )
                    let result = try await finishPending(pending) { [weak self] progress in
                        guard let self else { return }
                        if progress < 1 {
                            onUploadProgressChange?(.transferring(progress))
                        } else {
                            processingStartedAt = processingStartedAt ?? Date()
                            onUploadProgressChange?(.processing)
                        }
                    }
                    let processingStart = processingStartedAt ?? Date()
                    processingStartedAt = processingStart
                    onUploadProgressChange?(.processing)
                    let remainingFeedback = 0.45 - Date().timeIntervalSince(processingStart)
                    if remainingFeedback > 0 {
                        try? await Task.sleep(for: .seconds(remainingFeedback))
                    }
                    onUploadProgressChange?(.transferring(1))
                    try? await Task.sleep(for: .milliseconds(150))
                    onUploadProgressChange?(nil)
                    processingStartedAt = nil
                    try copyCompletedLink(result.url, version: &clipboardVersion)
                    try pendingUploads.remove(pending)
                    remember(result)
                    completed.append(result.url)
#if DEBUG
                    smokeLog("clipboard=\(pasteboard.string(forType: .string) ?? "")")
#endif
                    completionStatus = "Copied \(url.lastPathComponent)"
                } catch {
                    processingStartedAt = nil
                    onUploadProgressChange?(nil)
#if DEBUG
                    smokeLog("upload-error=\(String(reflecting: error))")
#endif
                    failureStatus = error.localizedDescription
                    if case MediaError.updateRequired = error { needsUpdate = true }
                    NSSound.beep()
                }
            }
            if failureStatus != nil { savePartialLinks(completed, scope: scope) }
            isUploading = false
            if needsUpdate { onUpdateRequired?() }
            else if let failureStatus {
                reportAttention(failureStatus)
            } else if let completionStatus {
                report(completionStatus)
            }
            onMenuBarStateChange?(failureStatus != nil ? .failure : .success)
#if DEBUG
            onSmokeTestComplete?(failureStatus == nil)
#endif
        }
    }

    func login() {
        guard !isBusy else { return }
        isUploading = true
        signingIn = true
        Task {
            do {
                let device = try await api.startLogin()
                NSWorkspace.shared.open(device.verificationUri)
                reportAttention("Approve code \(device.userCode) in your browser")
                _ = try await api.waitForApproval(device)
                report("Signed in")
            } catch {
                reportAttention(error.localizedDescription)
                NSSound.beep()
            }
            isUploading = false
            signingIn = false
        }
    }

    func logout() {
        guard !isBusy else { return }
        do {
            try Keychain.delete()
            recent.removeAll()
            recoveredLinks.removeAll()
            var cleanupFailed = false
            for file in [recoveredLinksURL, partialLinksURL] {
                do { try removeSavedLinks(at: file) }
                catch { cleanupFailed = true }
            }
            if cleanupFailed {
                reportAttention("Signed out, but saved links couldn’t be removed from \(pendingUploads.directory.path).")
            } else {
                report("Signed out")
            }
        } catch {
            reportAttention(error.localizedDescription)
            NSSound.beep()
        }
    }

    private struct SavedLinks: Codable {
        let scope: String
        let savedAt: Date
        let urls: [String]
    }

    private var partialLinksURL: URL { pendingUploads.directory.appending(path: "partial-links.json") }

    func clearPartialLinks() throws { try removeSavedLinks(at: partialLinksURL) }

    private func removeSavedLinks(at file: URL) throws {
        if unlink(file.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func savePartialLinks(_ completed: [String], scope: String?) {
        guard !completed.isEmpty, let scope else { return }
        let links = SavedLinks(scope: scope, savedAt: Date(), urls: Array(completed.suffix(5).reversed()))
        do {
            try writeLinks(links, to: partialLinksURL)
        } catch {
            reportAttention("Copy successful links from Recent Uploads before quitting. They couldn’t be saved.")
        }
    }

    private func writeLinks(_ links: some Encodable, to destination: URL) throws {
        let scratch = pendingUploads.directory.appending(path: ".staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = scratch.appending(path: "links.json")
        let data = try JSONEncoder().encode(links)
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(file.path, destination.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private struct RecoveredLink: Codable {
        let scope: String
        let savedAt: Date
        let url: String
    }

    private var recoveredLinksURL: URL { pendingUploads.directory.appending(path: "recovered-links.json") }
    private var recoveredLinks: [RecoveredLink] = []

    var recentLinks: [String] {
        let urls = recoveredLinks.filter { Date().timeIntervalSince($0.savedAt) < 7 * 86400 }.map(\.url)
        let recovered = Set(urls)
        return urls + recent.map(\.url).filter { !recovered.contains($0) }
    }

    private func persistRecoveredLinks(_ links: [RecoveredLink]) throws {
        if links.isEmpty { try removeSavedLinks(at: recoveredLinksURL) }
        else { try writeLinks(links, to: recoveredLinksURL) }
    }

    private func savedRecovery(now: Date) throws -> [RecoveredLink] {
        guard FileManager.default.fileExists(atPath: recoveredLinksURL.path) else { return [] }
        let lifetime: TimeInterval = 7 * 86400
        let data: Data
        do { data = try Data(contentsOf: recoveredLinksURL) }
        catch {
            guard let modified = try recoveredLinksURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= lifetime else { throw error }
            try removeSavedLinks(at: recoveredLinksURL)
            return []
        }
        guard let links = try? JSONDecoder().decode([RecoveredLink].self, from: data) else {
            try removeSavedLinks(at: recoveredLinksURL)
            return []
        }
        let valid = links.filter { now.timeIntervalSince($0.savedAt) < lifetime }
        if valid.count != links.count { try persistRecoveredLinks(valid) }
        return valid
    }

    func restoreRecoveredLinks(now: Date = Date()) {
        recoveredLinks = []
        do {
            let links = try savedRecovery(now: now)
            guard !links.isEmpty, let scope = api.approvalScope else { return }
            recoveredLinks = links.filter { $0.scope == scope }
        } catch { reportAttention("Couldn’t restore recovered links for this sign-in.") }
    }

    func saveRecoveredLink(_ url: String, scope: String?, now: Date = Date()) throws {
        guard let scope else { throw MediaError.message("Sign in to recover links.") }
        var links = try savedRecovery(now: now)
        if !links.contains(where: { $0.scope == scope && $0.url == url }) {
            guard links.count < 50 else {
                throw MediaError.message("Copy saved links from Recent Uploads, then choose Retry Pending Uploads.")
            }
            links.insert(RecoveredLink(scope: scope, savedAt: now, url: url), at: 0)
            try persistRecoveredLinks(links)
        }
        recoveredLinks = links.filter { $0.scope == scope }
    }

    func copyRecentLink(_ url: String) {
        let recovered = recoveredLinks.first { $0.url == url }
        if let recovered, recovered.scope != api.approvalScope || Date().timeIntervalSince(recovered.savedAt) >= 7 * 86400 {
            restoreRecoveredLinks()
            reportAttention("This recovered link is no longer available for this sign-in.")
            return
        }
        guard copy(url) else { reportAttention("Couldn’t copy the link."); return }
        if let recovered {
            do {
                let remaining = try savedRecovery(now: Date()).filter { $0.scope != recovered.scope || $0.url != url }
                try persistRecoveredLinks(remaining)
                recoveredLinks = remaining.filter { $0.scope == recovered.scope }
                remember(UploadResult(url: url, markdown: url, previewUrl: nil))
            } catch {
                reportAttention("Copied the link, but couldn’t clear its saved copy.")
                return
            }
        }
        report("Copied link")
    }

    func restorePartialLinks(now: Date = Date()) {
        guard FileManager.default.fileExists(atPath: partialLinksURL.path) else { return }
        let lifetime: TimeInterval = 7 * 86400
        let data = try? Data(contentsOf: partialLinksURL)
        if data == nil {
            // A temporary read failure must not discard recent links.
            guard let modified = try? partialLinksURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(modified) >= lifetime else {
                reportAttention("Couldn’t read saved links. Sago Drop will try again next launch.")
                return
            }
        }
        guard let data, let links = try? JSONDecoder().decode(SavedLinks.self, from: data),
              now.timeIntervalSince(links.savedAt) < lifetime else {
            do { try clearPartialLinks() }
            catch { reportAttention("Couldn’t remove saved links from \(partialLinksURL.path).") }
            return
        }
        guard links.scope == api.approvalScope else { return }
        recent = links.urls.prefix(5).map { UploadResult(url: $0, markdown: $0, previewUrl: nil) }
    }

    func remember(_ result: UploadResult) {
        recent.insert(result, at: 0)
        if recent.count > 5 { recent.removeLast() }
    }

    func report(_ status: String) {
        onStatus?(.completion(status))
    }

    func reportAttention(_ status: String) {
        onStatus?(.attention(status))
    }

    @discardableResult
    func copy(_ value: String) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(value, forType: .string)
    }

    private func finishPending(_ pending: PendingUpload, reviewed: Bool = false, onProgress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> UploadResult {
        do { return try await api.finish(pending, reviewed: reviewed, onProgress: onProgress) }
        catch let error as MediaError {
            if case .jobFailed = error { try pendingUploads.remove(pending) }
            throw error
        }
    }

    func resumePendingUploads(userInitiated: Bool = false) {
        guard !isBusy else { return }
        let pending: [PendingUpload]
        do { pending = try pendingUploads.all() }
        catch { reportAttention("Couldn’t restore pending uploads"); return }
        guard !pending.isEmpty else { return }
        isUploading = true
        let scope = api.approvalScope
        var approved = Set(pending.filter { $0.canResume(scope: scope) }.map(\.id))
        var clipboardVersion = pasteboard.changeCount
        let initiallyEmpty = pasteboard.types?.isEmpty == true
        var selectedNow = Set<String>()
        let review = pending.filter {
            !approved.contains($0.id) && (userInitiated || $0.publicUploadApproved != false)
        }
        let expiredReview = Set(review.filter { $0.isExpired() }.map(\.id))
        if !review.isEmpty, let onReviewPendingUploads {
            let selected = onReviewPendingUploads(review)
            do {
                try pendingUploads.recordChoices(selected, for: review, scope: scope)
                selectedNow = selected.intersection(review.map(\.id))
                approved.formUnion(selectedNow)
            } catch {
                isUploading = false
                reportAttention("Couldn’t save pending upload choices. Choose Retry Pending Uploads.")
                return
            }
        }
        guard !approved.isEmpty else { isUploading = false; return }
        onMenuBarStateChange?(.uploading)
        Task {
            var failed = false
            var didCopy = false
            var completed: [String] = []
            var needsUpdate = false
            for var upload in pending where approved.contains(upload.id) {
                upload.approvalScope = scope
                do {
                    onUploadProgressChange?(.processing)
                    let result = try await finishPending(upload, reviewed: expiredReview.contains(upload.id)) { [weak self] _ in self?.onUploadProgressChange?(.processing) }
                    // The clipboard may have changed while the app was closed.
                    let explicit = userInitiated || selectedNow.contains(upload.id)
                    // The current pasteboard owner can add data without changing changeCount.
                    let filledWhileWaiting = initiallyEmpty && !didCopy && pasteboard.types?.isEmpty != true
                    let copyRequested = explicit || (initiallyEmpty && approved.count == 1)
                    let shouldCopy = copyRequested && !filledWhileWaiting && pasteboard.changeCount == clipboardVersion
                    if shouldCopy {
                        try copyCompletedLink(result.url, version: &clipboardVersion)
                        didCopy = true
                        remember(result)
                        completed.append(result.url)
                    } else {
                        try saveRecoveredLink(result.url, scope: scope)
                    }
                    try pendingUploads.remove(upload)
                    if shouldCopy {
                        report("Copied \(upload.filename)")
                    } else {
                        report("Recovered \(upload.filename). Choose Copy in Recent Uploads to copy its link.")
                    }
                } catch {
                    failed = true
                    if case MediaError.updateRequired = error { needsUpdate = true; break }
                    else { reportAttention(error.localizedDescription) }
                }
            }
            if failed { savePartialLinks(completed, scope: scope) }
            isUploading = false
            if needsUpdate { onUpdateRequired?() }
            onUploadProgressChange?(nil)
#if DEBUG
            smokeLog("clipboard=\(pasteboard.string(forType: .string) ?? "")")
#endif
            let readyToPaste = didCopy && pasteboard.changeCount == clipboardVersion
            onMenuBarStateChange?(failed ? .failure : (readyToPaste ? .success : .idle))
#if DEBUG
            onSmokeTestComplete?(!failed)
#endif
        }
    }

    func copyCompletedLink(_ link: String, version: inout Int) throws {
        guard pasteboard.changeCount == version else {
            throw MediaError.message("The clipboard changed. Choose Retry Pending Uploads to copy the link.")
        }
        guard copy(link) else { throw MediaError.message("Couldn’t copy the link. Choose Retry Pending Uploads.") }
        version = pasteboard.changeCount
    }

    func cleanUpDiscordCache() {
        MediaPreparation.cleanUpDiscordCache {
            let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            return files ?? []
        }
    }

    private func copyFile(_ url: URL) throws {
        pasteboard.clearContents()
        guard pasteboard.writeObjects([url as NSURL]) else {
            throw MediaError.message("Couldn’t copy the prepared file")
        }
    }

    private func confirmPublicUpload(fileCount: Int) -> Bool {
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment["SAGO_MEDIA_SMOKE_PENDING"] != nil && environment["SAGO_MEDIA_SMOKE_TOKEN"] != nil { return true }
#endif
        guard !PublicUploadDisclosure.isAccepted(in: disclosureDefaults) else { return true }
        guard onPublicUploadDisclosure?(fileCount) == true else { return false }
        PublicUploadDisclosure.accept(in: disclosureDefaults)
        return true
    }

    private func cancelUpload() {
        isUploading = false
        onMenuBarStateChange?(.idle)
    }
}

enum Keychain {
    private static let service = "dev.hsichen.SagoDrop"
    private static let account = "upload-token"

    static func save(_ token: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        var value = query
        value[kSecValueData as String] = Data(token.utf8)
        guard SecItemAdd(value as CFDictionary, nil) == errSecSuccess else { throw MediaError.message("Could not save credentials in Keychain") }
    }

    static func load() throws -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8) else { throw MediaError.message("Could not read credentials from Keychain") }
        return token
    }

    static func delete() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MediaError.message("Could not remove credentials from Keychain") }
    }
}
