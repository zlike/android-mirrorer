import XCTest
@testable import AndroidMirrorerApp

final class VirtualDisplayAppTests: XCTestCase {
    func testPackagesPassThroughAndLabelsBecomeSearches() {
        XCTAssertEqual(VirtualDisplayApp.controlName(" com.android.chrome "), "com.android.chrome")
        XCTAssertEqual(VirtualDisplayApp.controlName("Google Maps"), "?Google Maps")
        XCTAssertEqual(VirtualDisplayApp.controlName("Chrome"), "?Chrome")
        XCTAssertEqual(VirtualDisplayApp.controlName("+com.example.app"), "+com.example.app")
    }

    func testEmptyOrUnsendableInputLaunchesNothing() {
        XCTAssertNil(VirtualDisplayApp.controlName(nil))
        XCTAssertNil(VirtualDisplayApp.controlName("   "))
        XCTAssertNil(VirtualDisplayApp.controlName("a\nb"))
        XCTAssertNil(VirtualDisplayApp.controlName(String(repeating: "x", count: 255)))
    }

    func testMalformedPackagesAreSearchedByLabel() {
        XCTAssertEqual(VirtualDisplayApp.controlName("com..app"), "?com..app")
        XCTAssertEqual(VirtualDisplayApp.controlName("1com.app"), "?1com.app")
    }
}
