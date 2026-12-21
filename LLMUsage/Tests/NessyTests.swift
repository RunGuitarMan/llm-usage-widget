import XCTest

final class NessyTests: XCTestCase {
    @MainActor func testNessyAndCustomPricing() async {
        await NessyScenarios.run { name, action in
            do { try await action() }
            catch { XCTFail("\(name): \(error)") }
        }
    }
}
