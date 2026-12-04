import XCTest
@testable import AndroidMirrorerApp

final class VirtualDisplayAppTests: XCTestCase {
    private typealias App = VirtualDisplayApp.App

    func testRequestsKeepPackagesAndSearchesAndResolveLabels() {
        XCTAssertEqual(VirtualDisplayApp.request(" com.android.chrome "), .direct("com.android.chrome"))
        XCTAssertEqual(VirtualDisplayApp.request("?You"), .direct("?You"))
        XCTAssertEqual(VirtualDisplayApp.request("+com.example.app"), .direct("+com.example.app"))
        XCTAssertEqual(VirtualDisplayApp.request("YouTube"), .label("YouTube", forceStop: false))
        XCTAssertEqual(VirtualDisplayApp.request("+ Google Maps"), .label("Google Maps", forceStop: true))
        XCTAssertEqual(VirtualDisplayApp.request("com..app"), .label("com..app", forceStop: false))
    }

    func testEmptyOrUnsendableInputLaunchesNothing() {
        XCTAssertNil(VirtualDisplayApp.request(nil))
        XCTAssertNil(VirtualDisplayApp.request("   "))
        XCTAssertNil(VirtualDisplayApp.request("a\nb"))
        XCTAssertNil(VirtualDisplayApp.request(String(repeating: "x", count: 255)))
    }

    func testParsesScrcpyAppListIncludingWrappedLongNames() {
        let long = "An Application Name Over Thirty Chars"
        let output = "[server] INFO: List of apps:\n"
            + " * " + "Settings".padding(toLength: 30, withPad: " ", startingAt: 0) + " com.android.settings\n"
            + " - " + "YouTube".padding(toLength: 30, withPad: " ", startingAt: 0) + " com.google.android.youtube\n"
            + " - " + long + "\n   " + String(repeating: " ", count: 30) + " com.example.long_name\n"
            + " - " + "YT Music".padding(toLength: 30, withPad: " ", startingAt: 0) + " com.google.android.apps.youtube.music\n"
        XCTAssertEqual(VirtualDisplayApp.parseAppList(output), [
            App(name: "Settings", package: "com.android.settings"),
            App(name: "YouTube", package: "com.google.android.youtube"),
            App(name: long, package: "com.example.long_name"),
            App(name: "YT Music", package: "com.google.android.apps.youtube.music")
        ])
    }

    func testExactLabelWinsOverPrefixMatchesThatScrcpyRejects() throws {
        let apps = [
            App(name: "YouTube", package: "com.google.android.youtube"),
            App(name: "YouTube Music", package: "com.google.android.apps.youtube.music"),
            App(name: "YouTube Kids", package: "com.google.android.apps.youtube.kids")
        ]
        XCTAssertEqual(try VirtualDisplayApp.resolve("youtube", in: apps), "com.google.android.youtube")
        XCTAssertEqual(try VirtualDisplayApp.resolve("YouTube M", in: apps), "com.google.android.apps.youtube.music")
        XCTAssertThrowsError(try VirtualDisplayApp.resolve("You", in: apps)) { error in
            XCTAssertEqual(error as? VirtualDisplayApp.ResolutionError,
                           .ambiguous("You", ["YouTube", "YouTube Music", "YouTube Kids"]))
        }
        XCTAssertThrowsError(try VirtualDisplayApp.resolve("Maps", in: apps)) { error in
            XCTAssertEqual(error as? VirtualDisplayApp.ResolutionError, .notFound("Maps"))
        }
    }

    func testDuplicateExactLabelsAcrossPackagesAreAmbiguous() {
        let apps = [App(name: "Mail", package: "com.a.mail"), App(name: "mail", package: "com.b.mail")]
        XCTAssertThrowsError(try VirtualDisplayApp.resolve("Mail", in: apps))
    }
}
