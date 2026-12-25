import FDBAppShell
import FDBCore
import Foundation
import Testing

@Suite("FDBAppShell Router")
struct FDBAppShellTests {
    @MainActor
    @Test("Routes valid fdb:// deep links and ignores malformed links")
    func routesIncomingDeepLinks() throws {
        let router = FDBAppShellRouter()
        let hubURL = try #require(URL(string: "fdb://hub"))
        #expect(router.handleIncomingURL(hubURL) == true)
        #expect(router.activeDeepLink == .hub)

        let invalidURL = try #require(URL(string: "https://example.com"))
        #expect(router.handleIncomingURL(invalidURL) == false)
        #expect(router.activeDeepLink == .hub)
    }
}
