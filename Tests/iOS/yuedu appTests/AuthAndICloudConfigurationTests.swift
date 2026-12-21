import Foundation
import Testing
@testable import yuedu_app

@Suite("Auth and iCloud configuration")
struct AuthAndICloudConfigurationTests {
    @Test("main app entitlements keep Apple sign-in and App Groups without iCloud")
    func mainAppEntitlementsKeepAppleSignInAndAppGroupsWithoutICloud() throws {
        let entitlements = try loadMainAppEntitlements()

        #expect(entitlements["com.apple.developer.applesignin"] as? [String] == ["Default"])
        #expect(entitlements["com.apple.developer.icloud-services"] == nil)
        #expect(entitlements["com.apple.developer.icloud-container-identifiers"] == nil)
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
