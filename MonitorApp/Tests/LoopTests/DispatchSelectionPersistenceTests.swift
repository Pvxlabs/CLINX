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

    private func makeTask(
        ref: String,
        provider: String,
        resolvedModel: String?,
        logicalModel: String? = nil,
        reasoning: String? = nil
    ) -> ObservedTask {
        ObservedTask(
            schemaVersion: "v1",
            taskRef: ref,
            executionRef: "exe_\(ref)",
            project: "/work/dev/orion-hft",
            title: "orion-hft「根治内存」",
            host: "p620",
            state: "COMPLETED",
            stage: "DONE",
            executionState: "COMPLETED",
            executionStage: "DONE",
            model: ModelIdentity(logical: logicalModel ?? provider, resolved: resolvedModel),
            reasoning: reasoning,
            currentActivity: CurrentActivity(kind: "done", label: "Completed", observedAt: nil),
            blocker: nil,
            timestamps: TaskTimestamps(
                createdAt: "2026-12-10T00:39:36Z",
                updatedAt: "2026-12-10T00:45:00Z",
                lastProgressAt: "2026-12-10T00:45:00Z",
                startedAt: "2026-12-10T00:39:37Z",
                completedAt: "2026-12-10T00:45:00Z",
                observedAt: "2026-12-10T00:45:01Z"
            ),
            elapsedSeconds: 320,
            codexRunning: false,
            retryRequired: false,
            mutationBoundary: MutationBoundary(
                observerReadOnly: true,
                allowedActions: [],
                executionOperationClasses: nil,
                executionSurface: "tmux",
                authorityStatus: "ok"
            ),
            routing: Routing(
                host: RouteComponent(identifier: "p620", status: "ok"),
                surface: RouteComponent(identifier: "tmux", status: "ok"),
                provider: RouteComponent(identifier: provider, status: "ok"),
                transport: RouteComponent(identifier: "ssh", status: "ok")
            ),
            phases: [],
            progressPercent: 100,
            progressBasis: "done",
            recentEvents: EventPage(
                schemaVersion: nil,
                taskRef: ref,
                observedAt: nil,
                items: [],
                nextCursor: "",
                hasMore: false,
                coverage: "complete"
            ),
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: nil,
            artifacts: [],
            artifactsStatus: "none",
            menuState: "completed"
        )
    }

    func testTaskModelResolutionMatchesCarbonHydrogenAndCLIDefault() {
        let carbon = CLIModelPreset.resolveForTask(
            provider: "agy",
            resolvedModel: "gemini-4-carbon",
            logicalModel: "agy",
            reasoning: "high"
        )
        XCTAssertEqual(carbon.preset.id, "gemini-4-carbon")
        XCTAssertEqual(carbon.preset.compactBadge, "4 Carbon")
        XCTAssertEqual(carbon.effort, .high)

        let carbonSuffixed = CLIModelPreset.resolveForTask(
            provider: "agy",
            resolvedModel: "gemini-4-carbon-high",
            logicalModel: "agy",
            reasoning: nil
        )
        XCTAssertEqual(carbonSuffixed.preset.id, "gemini-4-carbon")
        XCTAssertEqual(carbonSuffixed.effort, .high)

        let hydrogen = CLIModelPreset.resolveForTask(
            provider: "agy",
            resolvedModel: "gemini-4-hydrogen-high",
            logicalModel: "agy",
            reasoning: "high"
        )
        XCTAssertEqual(hydrogen.preset.id, "gemini-4-hydrogen")
        XCTAssertEqual(hydrogen.preset.compactBadge, "4 Hydrogen")
        XCTAssertEqual(hydrogen.effort, .high)

        let claudeDefault = CLIModelPreset.resolveForTask(
            provider: "claude",
            resolvedModel: "claude",
            logicalModel: "claude",
            reasoning: nil
        )
        XCTAssertEqual(claudeDefault.preset.id, "")
        XCTAssertEqual(claudeDefault.preset.compactBadge, "Claude")
        XCTAssertNil(claudeDefault.effort)
    }

    func testFollowUpInheritsTaskModelAndIsolatesPerThreadOverrides() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = DispatchStore(defaults: defaults)
        // Global default for agy is 4 Neon high.
        XCTAssertEqual(store.selectedModelID(for: "agy"), "gemini-4-neon")

        let carbonTask = makeTask(
            ref: "tsk_carbon_1",
            provider: "agy",
            resolvedModel: "gemini-4-carbon",
            reasoning: "high"
        )
        let threadID = "thread_carbon_1"

        // Composer reflects the task's actual Carbon High model instead of global 4 Neon.
        XCTAssertEqual(store.effectiveModelPreset(for: carbonTask, threadIdentity: threadID).compactBadge, "4 Carbon")
        XCTAssertEqual(store.effectiveEffort(for: carbonTask, threadIdentity: threadID), .high)

        // Follow-up inherits Carbon High instead of silently downgrading to 4 Neon.
        let inherited = store.resolvedFollowUpDispatchConfig(for: carbonTask, threadIdentity: threadID)
        XCTAssertEqual(inherited.model, "gemini-4-carbon-high")
        XCTAssertEqual(inherited.effort, "high")

        // Explicit per-thread override only changes that thread and never mutates global default.
        store.setThreadModelID("gemini-4-hydrogen", for: carbonTask, threadIdentity: threadID)
        store.setThreadEffort(.xhigh, for: carbonTask, threadIdentity: threadID)
        let overridden = store.resolvedFollowUpDispatchConfig(for: carbonTask, threadIdentity: threadID)
        XCTAssertEqual(overridden.model, "gemini-4-hydrogen-xhigh")
        XCTAssertEqual(overridden.effort, "xhigh")
        XCTAssertEqual(store.selectedModelID(for: "agy"), "gemini-4-neon")

        // Reset restores the task's original Carbon High model.
        store.resetThreadOverride(for: threadID)
        XCTAssertEqual(store.effectiveModelPreset(for: carbonTask, threadIdentity: threadID).compactBadge, "4 Carbon")
        XCTAssertEqual(store.effectiveEffort(for: carbonTask, threadIdentity: threadID), .high)
    }
}
