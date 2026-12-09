import Foundation
import XCTest
@testable import Loop

@MainActor
final class SupervisorUsageDisplayTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "loop.tests.supervisor.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testFeaturedUsagePlanPersistsAcrossRestarts() {
        let first = SupervisorStore(userDefaults: defaults)
        XCTAssertEqual(first.featuredUsagePlan, .opencode)

        first.featuredUsagePlan = .jev
        XCTAssertEqual(
            defaults.string(forKey: SupervisorStore.featuredUsagePlanDefaultsKey),
            SupervisorStore.UsagePlan.jev.rawValue
        )

        let reloaded = SupervisorStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.featuredUsagePlan, .jev)
        XCTAssertEqual(reloaded.resolvedFeaturedUsagePlan, .jev)
        XCTAssertEqual(reloaded.featuredUsageSummary.plan, .jev)
    }

    func testAllUsageSummariesIncludesEveryPlan() {
        let store = SupervisorStore(userDefaults: defaults)
        let plans = store.allUsageSummaries.map(\.plan)
        XCTAssertEqual(plans, [.opencode, .jev])
    }
}
