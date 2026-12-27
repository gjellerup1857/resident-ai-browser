import CefBridge
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

@Suite("PrismApp Smoke Tests")
struct PrismAppSmokeTests {
    @Test("PrismAppCore links cleanly")
    func appCoreLinks() {
        #expect(PrismAppCoreEntry.abiVersion() == 1)
    }
}
