import Foundation
import Testing
@testable import UaenaCore

@Suite("Uaena product isolation")
struct UaenaIdentityTests {
    @Test func releasesAndDevelopmentHaveSeparateNamespaces() {
        #expect(UaenaIdentity.namespace(for: "app.uaena.music") == "app.uaena.music")
        #expect(UaenaIdentity.namespace(for: "app.uaena.music.dev") == "app.uaena.music.dev")
        #expect(UaenaIdentity.namespace(for: "sb.moe.kumone.dev") == "app.uaena.music")
        #expect(UaenaIdentity.namespace(for: nil) == "app.uaena.music")
        // Development builds on every device share one sync folder.
        #expect(UaenaIdentity.syncDirectoryName(for: "app.uaena.music.dev") == "Uaena Dev")
        #expect(UaenaIdentity.syncDirectoryName(for: "app.uaena.music.dev2") == "Uaena Dev")
        #expect(UaenaIdentity.syncDirectoryName(for: "app.uaena.music") == "Uaena")
        #expect(UaenaPaths.applicationSupport.lastPathComponent == UaenaIdentity.namespace)
        #expect(UaenaPaths.imageCache.path.contains(UaenaIdentity.namespace + "/images"))
    }

    @Test func unreleasedRepositoryHasAnUnderstandableResponse() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/iuypf001126uk-dotcom/uaena-build/releases/latest"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
        #expect(throws: ReleaseChecker.UpdateError.self) {
            try ReleaseChecker.parseLatest(data: Data(), response: response)
        }
    }

    @Test func newReleaseUsesUaenaAsset() throws {
        let url = try #require(URL(string: "https://api.github.com/repos/iuypf001126uk-dotcom/uaena-build/releases/latest"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        let payload = Data(#"{"tag_name":"v0.1.1","html_url":"https://github.com/iuypf001126uk-dotcom/uaena-build/releases/tag/v0.1.1","assets":[{"name":"Uaena-iOS-0.1.1.ipa","browser_download_url":"https://github.com/iuypf001126uk-dotcom/uaena-build/releases/download/v0.1.1/Uaena-iOS-0.1.1.ipa"}]}"#.utf8)
        let release = try ReleaseChecker.parseLatest(data: payload, response: response)
        #expect(release.version == "0.1.1")
        #expect(release.ipaURL?.lastPathComponent == "Uaena-iOS-0.1.1.ipa")
    }
    @MainActor @Test func loginTransferRejectsOtherProductBeforeCredentialAccess() throws {
        let account = MusicAccount(id: "netease:42", provider: .netease, userID: "42",
                                   nickname: "Fixture", credentials: ["MUSIC_U": "synthetic"])
        let encoder = JSONEncoder()
        let old = MusicAccountManager.LoginTransfer(format: "kumone-login", version: 1, accounts: [account])
        let text = String(decoding: try encoder.encode(old), as: UTF8.self)
        #expect(throws: (any Error).self) { try MusicAccountManager.decodeLoginTransfer(text) }
        let current = MusicAccountManager.LoginTransfer(format: "uaena-login", version: 1, accounts: [account])
        let accepted = try MusicAccountManager.decodeLoginTransfer(String(decoding: try encoder.encode(current), as: UTF8.self))
        #expect(accepted.accounts.first?.id == "netease:42")
    }
}
