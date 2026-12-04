import XCTest
@testable import EmusLink

final class LocationProviderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testGPSOnlyRunsWithTheModule() {
        XCTAssertFalse(LocationProvider.shouldRun(enabled: true, linkUp: false, linkLostAt: nil, now: now),
                       "never connected: off")
        XCTAssertTrue(LocationProvider.shouldRun(enabled: true, linkUp: true, linkLostAt: nil, now: now))
        XCTAssertFalse(LocationProvider.shouldRun(enabled: false, linkUp: true, linkLostAt: nil, now: now),
                       "switched off in Settings")
    }

    func testGPSKeepsRunningBrieflyAfterTheLinkDrops() {
        let lost = now.addingTimeInterval(-30)
        XCTAssertTrue(LocationProvider.shouldRun(enabled: true, linkUp: false, linkLostAt: lost, now: now))
        let longAgo = now.addingTimeInterval(-LocationProvider.linkGrace)
        XCTAssertFalse(LocationProvider.shouldRun(enabled: true, linkUp: false, linkLostAt: longAgo, now: now))
    }
}
