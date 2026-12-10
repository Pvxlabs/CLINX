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

        first.featuredUsagePlan = .agy
        XCTAssertEqual(
            defaults.string(forKey: SupervisorStore.featuredUsagePlanDefaultsKey),
            SupervisorStore.UsagePlan.agy.rawValue
        )

        let reloaded = SupervisorStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.featuredUsagePlan, .agy)
        XCTAssertEqual(reloaded.resolvedFeaturedUsagePlan, .agy)
        XCTAssertEqual(reloaded.featuredUsageSummary.plan, .agy)
    }

    func testAllUsageSummariesIncludesEveryPlan() {
        let store = SupervisorStore(userDefaults: defaults)
        let plans = store.allUsageSummaries.map(\.plan)
        XCTAssertEqual(plans, [.agy, .opencode, .jev])
    }

    func testParseAgyUsageJSONAndSummary() {
        let raw = #"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","description":"Gemini 4","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.5834,"reset_time":"2026-12-13T17:06:04Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.3821,"reset_time":"2026-12-10T06:51:15Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.3751},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1.0}]}]}}}
        """#
        let quota = SupervisorStore.parseAgyUsageJSON(raw, sourceLabel: "本机 agy")
        XCTAssertNotNil(quota)
        XCTAssertEqual(quota?.groups.count, 2)
        XCTAssertEqual(quota?.groups[0].buckets.count, 2)

        let store = SupervisorStore(userDefaults: defaults)
        store.applyAgyOutcome(.success(quota!))

        let summary = store.usageSummary(for: .agy)
        XCTAssertTrue(summary.configured)
        XCTAssertEqual(summary.online, true)
        XCTAssertEqual(summary.valueLabel, "38%")
        XCTAssertEqual(summary.detailLine, "Gemini 5h 38% · 周 58% · Claude 周 38%")
    }

    func testParseAgyUsagePTYOutput() {
        let raw = """
        └ Models & Quota
          Account: user@example.com

        GEMINI MODELS
          Weekly Limit Remaining
        [█████████████████████████████░░░░░░░░░░░░░░░░░░░░░] 58.34%
            Refreshes in 3d 13h 49m
          Five Hour Limit Remaining
        [███████████████████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░] 38.21%
        Refreshes in 3h 34m

        CLAUDE AND GPT MODELS
          Weekly Limit Remaining
        [███████████████████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░] 37.51%
        Refreshes in 5d 6h 29m
          Five Hour Limit Remaining
        [██████████████████████████████████████████████████] 100.00%
        Quota available
        """
        let quota = SupervisorStore.parseAgyUsagePTY(raw, sourceLabel: "本机 agy")
        XCTAssertNotNil(quota)
        XCTAssertEqual(quota?.account, "user@example.com")
        XCTAssertEqual(quota?.groups.count, 2)
        XCTAssertEqual(quota?.groups[0].buckets.first(where: { $0.window == "5h" })?.refreshHint, "3h 34m")
        XCTAssertEqual(Int((quota?.groups[1].buckets.first(where: { $0.window == "5h" })?.remainingPercent ?? 0).rounded()), 100)
    }
}
