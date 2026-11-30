import Foundation
import XCTest
@testable import IntentsExtensionLib

final class IntentHandlerIdentityTests: XCTestCase {
    func testExtensionEntryPointAndDefaultHandlerHaveDistinctRuntimeNames() {
        XCTAssertEqual(NSStringFromClass(IntentHandler.self), "IntentHandler")
        XCTAssertNotEqual(NSStringFromClass(DefaultIntentHandler.self), "IntentHandler")
        XCTAssertTrue(NSClassFromString("IntentHandler") === IntentHandler.self)
    }
}
