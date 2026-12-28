import Foundation
import Testing
@testable import SagoDrop

@Test func comparesReleaseVersions() {
    #expect(AutoUpdateVersion("v1.9.0") < AutoUpdateVersion("1.10.0"))
    #expect(AutoUpdateVersion("1.0.0-beta.2") < AutoUpdateVersion("1.0.0-beta.11"))
    #expect(AutoUpdateVersion("1.0.0-beta.11") < AutoUpdateVersion("1.0.0"))
    #expect(AutoUpdateVersion("v1.2.0") == AutoUpdateVersion("1.2.0"))
}

@Test func extractsUpdateChecksumFromCask() {
    let cask = """
    cask "sago-drop" do
      version "0.9.0"
      sha256 "ABCDEF1234"
    end
    """

    #expect(AutoUpdateCaskParser.extractSHA256(from: cask) == "abcdef1234")
}

@Test func describesAutoUpdateMenuStates() {
    let candidate = AutoUpdateCandidate(
        version: "0.9.0",
        archiveURL: URL(string: "https://example.com/Sago-Drop-0.9.0.zip")!,
        expectedSHA256: "abc123"
    )

    let states: [AutoUpdateStatus] = [
        .idle, .checking, .upToDate, .updateAvailable(candidate), .downloading(candidate), .installing(candidate)
    ]
    for state in states {
        #expect(state.shouldShowInMenu)
    }
    #expect(AutoUpdateStatus.idle.menuTitle == "Check for Updates…")
    #expect(AutoUpdateStatus.updateAvailable(candidate).menuTitle == "Update Available")
    #expect(!AutoUpdateStatus.downloading(candidate).canActivate)
}

@Test func pinsAutoUpdatesToSagoDropSigningIdentity() {
    #expect(GitHubReleaseUpdateClient.codeSigningRequirement.contains("dev.hsichen.SagoDrop"))
    #expect(GitHubReleaseUpdateClient.codeSigningRequirement.contains("D925G8G7CS"))
}

@MainActor
@Test func replacementChecksForNewWorkAndReleasesTheLockOnFailure() async throws {
    let model = UploadModel()
    let files = [URL(fileURLWithPath: "/fixture.png")]
    model.isUploading = true
    do {
        try await model.withAppReplacement { Issue.record("Should not replace during recovery") }
        Issue.record("Expected busy error")
    } catch is MediaError {}
    model.isUploading = false
    do {
        try await model.withAppReplacement {
            await Task.yield()
            #expect(!model.accepts(files))
            #expect(!model.isUploading)
            throw CancellationError()
        }
    } catch is CancellationError {}
    #expect(model.accepts(files))
}
