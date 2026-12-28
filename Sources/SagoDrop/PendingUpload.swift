import CryptoKit
import Foundation

struct PendingUpload: Codable, Sendable, Equatable {
    let id: String
    let fileURL: URL
    let filename: String
    let sha256: String
    let baseURL: URL
    let createdAt: Date
    // Missing on jobs written before consent was recorded per upload.
    var publicUploadApproved: Bool?

    var approvalScope: String?

    func isExpired(now: Date = Date()) -> Bool { now.timeIntervalSince(createdAt) >= 7 * 86400 }

    func canResume(scope: String?, now: Date = Date()) -> Bool {
        publicUploadApproved == true && scope != nil && approvalScope == scope &&
            !isExpired(now: now)
    }

    fileprivate var choiceKey: String { "\(id):\(sha256)" }
}

struct PendingUploadStore: Sendable {
    let directory: URL

    init(directory: URL? = nil) {
#if DEBUG
        if let path = ProcessInfo.processInfo.environment["SAGO_MEDIA_SMOKE_PENDING"] {
            self.directory = URL(fileURLWithPath: path)
            return
        }
#endif
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Sago Drop/Pending Uploads", directoryHint: .isDirectory)
    }

    func cleanUpInterruptedStaging(now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)
        ) else { return }
        for file in files where file.lastPathComponent.hasPrefix(".staging-") {
            guard UUID(uuidString: String(file.lastPathComponent.dropFirst(".staging-".count))) != nil,
                  let info = try? file.resourceValues(forKeys: keys),
                  info.isDirectory == true, info.isSymbolicLink == false,
                  let modified = info.contentModificationDate,
                  now.timeIntervalSince(modified) > 86400 else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    func stage(_ source: URL, filename: String, baseURL: URL, publicUploadApproved: Bool? = nil, approvalScope: String? = nil, validateSource: () throws -> Void = {}) throws -> PendingUpload {
        let id = UUID().uuidString.lowercased()
        let destination = directory.appending(path: id, directoryHint: .isDirectory)
        let folder = directory.appending(path: ".staging-" + id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let fileURL = folder.appending(path: source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: fileURL)
            try validateSource()
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hasher.update(data: data) }
            let pending = PendingUpload(id: id, fileURL: destination.appending(path: source.lastPathComponent), filename: filename,
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(), baseURL: baseURL, createdAt: Date(),
                publicUploadApproved: publicUploadApproved, approvalScope: approvalScope)
            try JSONEncoder().encode(pending).write(to: folder.appending(path: "job.json"), options: .atomic)
            try FileManager.default.moveItem(at: folder, to: destination)
            // A crash before this write leaves an unapproved job for review.
            if let publicUploadApproved, var choices = try? recoveryChoices() {
                choices[pending.choiceKey] = Choice(approved: publicUploadApproved, scope: approvalScope)
                try? saveChoices(choices)
            }
            return pending
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private var choicesURL: URL { directory.appending(path: "recovery-choices.json") }

    private struct Choice: Codable {
        let approved: Bool
        let scope: String?
    }

    private func recoveryChoices() throws -> [String: Choice] {
        guard FileManager.default.fileExists(atPath: choicesURL.path) else { return [:] }
        let data = try Data(contentsOf: choicesURL)
        if let choices = try? JSONDecoder().decode([String: Choice].self, from: data) { return choices }
        // Preserve older declines. Unbound approvals require a new review.
        let legacy = try JSONDecoder().decode([String: Bool].self, from: data)
        return legacy.mapValues { Choice(approved: $0, scope: nil) }
    }

    func recordChoices(_ selected: Set<String>, for reviewed: [PendingUpload], scope: String?) throws {
        let current = try all()
        let byKey = Dictionary(uniqueKeysWithValues: current.map { ($0.choiceKey, $0) })
        var choices: [String: Choice] = [:]
        for job in current {
            if let approved = job.publicUploadApproved {
                choices[job.choiceKey] = Choice(approved: approved, scope: job.approvalScope)
            }
        }
        for job in reviewed {
            guard byKey[job.choiceKey] == job else { throw MediaError.message("Pending uploads changed. Please retry.") }
            choices[job.choiceKey] = Choice(approved: selected.contains(job.id), scope: scope)
        }
        // Publish the whole decision before starting any network work.
        try saveChoices(choices)
    }

    private func saveChoices(_ choices: [String: Choice]) throws {
        try JSONEncoder().encode(choices).write(to: choicesURL, options: .atomic)
    }

    func hasUploads() throws -> Bool {
        try !readUploads(checkingPresence: true).isEmpty
    }

    func all() throws -> [PendingUpload] {
        try readUploads(checkingPresence: false).sorted { $0.createdAt < $1.createdAt }
    }

    private func readUploads(checkingPresence: Bool) throws -> [PendingUpload] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let choices: [String: Choice]? = checkingPresence ? [:] : (try? recoveryChoices())
        var uploads: [PendingUpload] = []
        var decodingError: DecodingError?
        for folder in folders where !folder.lastPathComponent.hasPrefix(".staging-") {
            let manifest = folder.appending(path: "job.json")
            guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
            let data = try Data(contentsOf: manifest)
            // A later read error would prevent retrying the queue, even after a valid job.
            if checkingPresence && !uploads.isEmpty { continue }
            do {
                var job = try JSONDecoder().decode(PendingUpload.self, from: data)
                guard job.id == folder.lastPathComponent else {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Upload ID differs from folder"))
                }
                // Never fall back to an older manifest approval after a later decline.
                job.publicUploadApproved = choices?[job.choiceKey]?.approved
                job.approvalScope = choices?[job.choiceKey]?.scope
                uploads.append(job)
            } catch let error as DecodingError {
                decodingError = error
            }
        }
        if uploads.isEmpty, let decodingError { throw decodingError }
        return uploads
    }

    func remove(_ upload: PendingUpload) throws {
        try FileManager.default.removeItem(at: directory.appending(path: upload.id))
        if var choices = try? recoveryChoices(), choices.removeValue(forKey: upload.choiceKey) != nil {
            try? saveChoices(choices)
        }
    }
}

struct UploadJob: Decodable {
    let id: String
    let status: String
    let result: UploadResult?
    let error: String?
}
