import XCTest
@testable import PhotoDigger

final class FeatureTests: XCTestCase {
    func testFeatureHasExactlySevenUniqueCasesAndTitles() {
        XCTAssertEqual(Feature.allCases.count, 7, "there must be exactly seven workflows")
        XCTAssertEqual(Set(Feature.allCases).count, 7, "workflows must be unique cases")
        let titles = Feature.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, 7, "workflows must have unique titles")
        XCTAssertTrue(titles.allSatisfy { !$0.isEmpty }, "every workflow needs a title")
    }
}
