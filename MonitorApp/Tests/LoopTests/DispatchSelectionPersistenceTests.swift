import XCTest
@testable import Loop

@MainActor
final class DispatchSelectionPersistenceTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.pvxlabs.loop.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testSelectedCLISurvivesRestartWithStaleLocalCLIsCache() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Simulate stale probe cache that only recorded ["claude"] before agy was installed.
        defaults.set(["claude"], forKey: "monitor.dispatch.localCLIs.v1")

        let first = DispatchStore(defaults: defaults)
        first.selectedCLI = "agy"
        first.setSelectedModelID("gemini-4-hydrogen", for: "agy")
        first.setSelectedEffort(.xhigh, for: "agy")

        // Relaunch store from same UserDefaults.
        let reloaded = DispatchStore(defaults: defaults)
        XCTAssertEqual(reloaded.selectedCLI, "agy")
        XCTAssertEqual(reloaded.selectedModelID(for: "agy"), "gemini-4-hydrogen")
        XCTAssertEqual(reloaded.selectedEffort(for: "agy"), .xhigh)
    }

    func testSelectingModelForProviderRemembersProviderAsLastCLI() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DispatchStore(defaults: defaults)
        XCTAssertEqual(store.selectedCLI, "claude")

        // Changing model inside an existing agy conversation should remember agy for next + Loop.
        store.setSelectedModelID("gemini-4-hydrogen", for: "agy")
        XCTAssertEqual(store.selectedCLI, "agy")

        let reloaded = DispatchStore(defaults: defaults)
        XCTAssertEqual(reloaded.selectedCLI, "agy")
        XCTAssertEqual(reloaded.selectedModelID(for: "agy"), "gemini-4-hydrogen")
    }

    func testSwitchingTargetDoesNotResetSavedCLI() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["claude"], forKey: "monitor.dispatch.localCLIs.v1")
        let store = DispatchStore(defaults: defaults)
        store.selectedCLI = "agy"
        store.setSelectedModelID("gemini-4-hydrogen", for: "agy")

        store.selectedTarget = .ssh(alias: "p620")
        XCTAssertEqual(store.selectedCLI, "agy")
        store.selectedTarget = .local
        XCTAssertEqual(store.selectedCLI, "agy")
    }
}
