import ApelinProtocol
import XCTest

/// 新建工作区与远端设置共用这一校验；拒绝地址中的凭据进入首条消息。
final class GitRepositoryAddressTests: XCTestCase {
    func testHTTPSAddressesWithoutCredentialsAreImportable() {
        for address in ["https://github.com/owner/repository", "https://example.test/team/repo.git", "https://example.test:8443/repo.git"] {
            XCTAssertNil(GitRemoteURL.problem(address), address)
        }
    }

    func testSecretsQueriesFragmentsAndControlCharactersAreRefused() {
        for address in [
            "http://example.test/repo.git", "git@example.test:repo.git", "https://user@example.test/repo.git",
            "https://user:synthetic-token@example.test/repo.git", "https://example.test/repo.git?token=synthetic-token",
            "https://example.test/repo.git#synthetic-token", "https://example.test/a b.git", "https://example.test/repo\n.git",
            "https://example.test/repo\0.git", "", "https://",
        ] {
            XCTAssertNotNil(GitRemoteURL.problem(address), address)
        }
    }
}
