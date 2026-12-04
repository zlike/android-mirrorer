import XCTest
@testable import MediaPipeline

final class AnnexBTests: XCTestCase {
    func testMixedStartCodesLeadingAndTrailingZeros() throws {
        let data = Data([0, 0, 0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce, 0, 0])
        XCTAssertEqual(try AnnexB.split(data), [Data([0x67, 0x42]), Data([0x68, 0xce])])
    }

    func testEmulationPreventionDoesNotSplitPayload() throws {
        let nalu = Data([0x65, 0, 0, 3, 1, 2])
        XCTAssertEqual(try AnnexB.split(Data([0, 0, 1]) + nalu), [nalu])
        XCTAssertEqual(try AnnexB.lengthPrefixed([nalu]), Data([0, 0, 0, 6]) + nalu)
    }

    func testRejectsMissingEmptyAndJunkPrefixedUnits() {
        for bytes: [UInt8] in [[], [0x67, 1], [0, 0, 1], [2, 0, 0, 1, 0x67],
                              [0, 0, 1, 0, 0, 1, 0x67]] {
            XCTAssertThrowsError(try AnnexB.split(Data(bytes)), "\(bytes)")
        }
        XCTAssertThrowsError(try AnnexB.lengthPrefixed([]))
        XCTAssertThrowsError(try AnnexB.lengthPrefixed([Data()]))
    }

    func testExtractsH264ParameterSetsAndPreservesMultipleSets() throws {
        let units = [Data([0x09, 0xf0]), Data([0x67, 1]), Data([0x67, 2]), Data([0x68, 3]), Data([0x65, 4])]
        let sets = try VideoParameterSets(annexB: annexB(units), codec: .h264)
        XCTAssertEqual(sets.sps, [units[1], units[2]])
        XCTAssertEqual(sets.pps, [units[3]])
        XCTAssertTrue(sets.vps.isEmpty)
    }

    func testExtractsHEVCParameterSets() throws {
        let units = [Data([0x40, 1, 4]), Data([0x42, 1, 5]), Data([0x44, 1, 6]), Data([0x26, 1, 7])]
        let sets = try VideoParameterSets(annexB: annexB(units), codec: .h265)
        XCTAssertEqual(sets.vps, [units[0]])
        XCTAssertEqual(sets.sps, [units[1]])
        XCTAssertEqual(sets.pps, [units[2]])
    }

    func testRejectsIncompleteSetsAndMalformedHeaders() {
        XCTAssertThrowsError(try VideoParameterSets(annexB: annexB([Data([0x67, 1])]), codec: .h264))
        XCTAssertThrowsError(try VideoParameterSets(annexB: annexB([Data([0x42, 1]), Data([0x44, 1])]), codec: .h265))
        XCTAssertThrowsError(try VideoParameterSets(annexB: annexB([Data([0xc0, 1])]), codec: .h265))
        XCTAssertThrowsError(try VideoParameterSets(annexB: annexB([Data([0x40, 0])]), codec: .h265))
        XCTAssertThrowsError(try VideoParameterSets(annexB: annexB([Data([0x40])]), codec: .h265))
    }
}

func annexB(_ units: [Data]) -> Data {
    units.reduce(into: Data()) { $0.append(Data([0, 0, 0, 1]) + $1) }
}
