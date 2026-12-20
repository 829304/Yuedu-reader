import Foundation
import Testing
@testable import yuedu_app

@Suite("Auth and iCloud configuration")
struct AuthAndICloudConfigurationTests {
    @Test("main app entitlements enable Apple sign-in and CloudKit")
    func mainAppEntitlementsEnableAppleSignInAndCloudKit() throws {
        let entitlements = try loadMainAppEntitlements()

        #expect(entitlements["com.apple.developer.applesignin"] as? [String] == ["Default"])
        #expect(entitlements["com.apple.developer.icloud-services"] as? [String] == ["CloudKit"])
        #expect(entitlements["com.apple.developer.icloud-container-identifiers"] as? [String] == [
            "iCloud.com.829304.yuedureader"
        ])
        #expect(entitlements["com.apple.security.application-groups"] as? [String] == [
            "group.com.829304.yuedureader"
        ])
    }

    @Test("Info.plist drops upstream Google Sign-In scheme and keeps book source import schemes")
    func infoPlistSchemesAndClientID() throws {
        let infoPlist = try loadRepoPlist(relativePath: "Info.plist")

        #expect(infoPlist["GIDClientID"] == nil)

        let urlTypes = try #require(infoPlist["CFBundleURLTypes"] as? [[String: Any]])
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        #expect(schemes.contains("yuedu"))
        #expect(schemes.contains("legado"))
        #expect(!schemes.contains { $0.hasPrefix("com.googleusercontent.apps.540650701012") })
    }

    @Test("About brand config points to independent repo and uses in-app legal docs")
    @MainActor
    func aboutBrandConfigValues() {
        #expect(AboutBrandConfig.sourceCodeURL?.absoluteString == "https://github.com/829304/Yuedu-reader")
        #expect(AboutBrandConfig.showsUpstreamContactChannels == false)
        #expect(AboutBrandConfig.usesInAppLegalDocuments == true)
    }

    @Test("iCloud payload covers existing sync data files")
    func iCloudPayloadCoversExistingSyncDataFiles() {
        let applicationSupportDirectory = URL(
            fileURLWithPath: "/tmp/yuedu-application-support",
            isDirectory: true
        )
        let libraryDirectory = URL(fileURLWithPath: "/tmp/yuedu-library", isDirectory: true)
        let bookSourcesFile = applicationSupportDirectory.appendingPathComponent("book_sources.json")
        let booksMetadataFile = applicationSupportDirectory.appendingPathComponent("books_meta.json")

        let files = ICloudSyncPayload.defaultFiles(
            bookSourcesFile: bookSourcesFile,
            booksMetadataFile: booksMetadataFile,
            libraryDirectory: libraryDirectory
        )

        #expect(files.map(\.recordName) == [
            "book_sources",
            "books_meta",
            "replace_rules"
        ])
        #expect(files.map(\.localURL.lastPathComponent) == [
            "book_sources.json",
            "books_meta.json",
            "replace_rules.json"
        ])
        #expect(files.map { $0.localURL.deletingLastPathComponent() } == [
            applicationSupportDirectory,
            applicationSupportDirectory,
            libraryDirectory
        ])
    }

    @Test("sign-in sync waits for choice before overwriting remote backup")
    func signInSyncWaitsForChoiceBeforeOverwritingRemoteBackup() {
        let remoteManifest = ICloudSyncManifest(
            deviceId: "other-device",
            deviceName: "Other iPhone",
            backupDate: Date(timeIntervalSince1970: 100),
            appVersion: "1.0"
        )

        #expect(ICloudSyncManager.signInAction(
            remoteManifest: nil,
            hasLocalData: true,
            currentDeviceId: "this-device"
        ) == .backup)
        #expect(ICloudSyncManager.signInAction(
            remoteManifest: remoteManifest,
            hasLocalData: false,
            currentDeviceId: "this-device"
        ) == .restore)
        #expect(ICloudSyncManager.signInAction(
            remoteManifest: remoteManifest,
            hasLocalData: true,
            currentDeviceId: "this-device"
        ) == .waitForUserChoice)
        #expect(ICloudSyncManager.signInAction(
            remoteManifest: remoteManifest,
            hasLocalData: true,
            currentDeviceId: "other-device"
        ) == .backup)
    }

    private func loadMainAppEntitlements() throws -> [String: Any] {
        try loadRepoPlist(relativePath: "Resources/Yuedu-Reader.entitlements")
    }

    private func loadRepoPlist(relativePath: String) throws -> [String: Any] {
        let fileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = try #require(findRepoRoot(from: fileURL))
        let plistURL = repoRoot.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: plistURL)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(plist as? [String: Any])
    }

    private func findRepoRoot(from fileURL: URL) -> URL? {
        var candidate = fileURL.deletingLastPathComponent()
        while candidate.path != "/" {
            if FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("Yuedu-Reader.xcodeproj").path
            ) {
                return candidate
            }
            candidate.deleteLastPathComponent()
        }
        return nil
    }
}
