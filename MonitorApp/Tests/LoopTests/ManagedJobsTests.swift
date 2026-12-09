import Foundation
import XCTest
@testable import Loop

// Verifies the exact `jobs` projection emitted by kernel
// `engine::jobs::job_json` on `GET /v1/tasks/{task_ref}` and the presentation
// helpers built on top of it.

final class ManagedJobsTests: XCTestCase {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    // MARK: - Fixtures

    private func fixtureResponse(_ name: String) throws -> [String: Any] {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "api-examples", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let examples = try XCTUnwrap(root["examples"] as? [[String: Any]])
        let record = try XCTUnwrap(examples.first { $0["name"] as? String == name })
        return try XCTUnwrap(record["response"] as? [String: Any])
    }

    private func runningJobJSON() -> [String: Any] {
        [
            "job_ref": "job_train",
            "name": "train",
            "command": "python train.py",
            "cwd": "/work/dev/orion-hft",
            "state": "RUNNING",
            "pid": 4321,
            "pgid": 4321,
            "exit_code": NSNull(),
            "cpu_pct": 87.5,
            "rss_bytes": 268_435_456,
            "elapsed_seconds": 83,
            "params": ["epochs": 10, "lr": 0.001, "tag": "segA"],
            "progress": ["done": 1, "total": 3, "label": "segA"],
            "metrics": ["loss": 0.231, "acc": 0.87],
            "expected_artifacts": [
                ["path": "/work/dev/orion-hft/out/segA.bin", "exists": true, "bytes": 2_048, "ok": true],
            ],
            "log_path": "/tmp/loop-jobs/job_train.log",
            "log_tail": "epoch 1/3\nloss=0.231\n",
            "started_at": "2026-12-09T01:00:00Z",
            "updated_at": "2026-12-09T01:01:23Z",
            "completed_at": NSNull(),
        ]
    }

    private func decodeJob(_ object: [String: Any]) throws -> ManagedJob {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try decoder.decode(ManagedJob.self, from: data)
    }

    // MARK: - Decoding

    func testRunningJobDecodesExactServerShape() throws {
        let job = try decodeJob(runningJobJSON())

        XCTAssertEqual(job.jobRef, "job_train")
        XCTAssertEqual(job.name, "train")
        XCTAssertEqual(job.command, "python train.py")
        XCTAssertEqual(job.cwd, "/work/dev/orion-hft")
        XCTAssertEqual(job.state, "RUNNING")
        XCTAssertEqual(job.pid, 4321)
        XCTAssertEqual(job.pgid, 4321)
        XCTAssertNil(job.exitCode)
        XCTAssertEqual(job.cpuPct, 87.5)
        XCTAssertEqual(job.rssBytes, 268_435_456)
        XCTAssertEqual(job.elapsedSeconds, 83)
        XCTAssertEqual(job.logPath, "/tmp/loop-jobs/job_train.log")
        XCTAssertEqual(job.logTail, "epoch 1/3\nloss=0.231\n")
        XCTAssertEqual(job.startedAt, "2026-12-09T01:00:00Z")
        XCTAssertEqual(job.updatedAt, "2026-12-09T01:01:23Z")
        XCTAssertNil(job.completedAt)
        XCTAssertEqual(job.expectedArtifacts.count, 1)
        XCTAssertEqual(job.status, .running)
        XCTAssertTrue(job.isActive)
        XCTAssertFalse(job.isTerminal)
    }

    func testCompletedJobDecodesExitCodeAndArtifacts() throws {
        var object = runningJobJSON()
        object["state"] = "COMPLETED"
        object["exit_code"] = 0
        object["completed_at"] = "2026-12-09T01:05:00Z"
        object["expected_artifacts"] = [
            ["path": "/work/out/a.bin", "exists": true, "bytes": 1_048_576, "ok": true],
            ["path": "/work/out/b.bin", "exists": false, "bytes": NSNull(), "ok": false],
        ]

        let job = try decodeJob(object)
        XCTAssertEqual(job.status, .completed)
        XCTAssertTrue(job.isTerminal)
        XCTAssertFalse(job.isActive)
        XCTAssertEqual(job.exitCode, 0)
        XCTAssertEqual(job.completedAt, "2026-12-09T01:05:00Z")
        XCTAssertEqual(job.expectedArtifacts[0].bytesText, "1.0 MB")
        XCTAssertEqual(job.expectedArtifacts[0].displayName, "a.bin")
        XCTAssertFalse(job.expectedArtifacts[1].ok)
        XCTAssertNil(job.expectedArtifacts[1].bytesText)
    }

    func testParamAndMetricRowsAreSorted() throws {
        let job = try decodeJob(runningJobJSON())
        XCTAssertEqual(job.paramRows.map { $0.key }, ["epochs", "lr", "tag"])
        XCTAssertEqual(job.paramRows.first { $0.key == "epochs" }?.value, "10")
        XCTAssertEqual(job.paramRows.first { $0.key == "lr" }?.value, "0.001")
        XCTAssertEqual(job.metricRows.map { $0.key }, ["acc", "loss"])
        XCTAssertEqual(job.metricRows.first { $0.key == "loss" }?.value, "0.231")
    }

    func testArbitraryJSONValuesRender() throws {
        var object = runningJobJSON()
        object["metrics"] = [
            "stage": "eval",
            "ok": true,
            "tags": ["a", "b"],
            "missing": NSNull(),
        ]
        let job = try decodeJob(object)
        let rows = Dictionary(uniqueKeysWithValues: job.metricRows.map { ($0.key, $0.value) })
        XCTAssertEqual(rows["stage"], "eval")
        XCTAssertEqual(rows["ok"], "true")
        XCTAssertEqual(rows["missing"], "—")
        XCTAssertEqual(rows["tags"], "[\"a\",\"b\"]")
    }

    // MARK: - Progress helpers

    func testDoneOverTotalProgressText() throws {
        let job = try decodeJob(runningJobJSON())
        XCTAssertEqual(job.progressDone, 1)
        XCTAssertEqual(job.progressTotal, 3)
        XCTAssertEqual(job.progressFraction ?? -1, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(job.progressText, "1/3 · segA · 33%")
        XCTAssertEqual(job.cpuText, "88%")
        XCTAssertEqual(job.rssText, "256.0 MB")
        XCTAssertEqual(job.elapsedText, "1m 23s")
    }

    func testPercentOnlyProgressIsDeterminate() throws {
        var object = runningJobJSON()
        object["progress"] = ["percent": 45]
        let job = try decodeJob(object)
        XCTAssertEqual(job.progressFraction ?? -1, 0.45, accuracy: 0.0001)
        XCTAssertEqual(job.progressText, "45%")
    }

    func testPctKeyAndFractionKey() throws {
        var object = runningJobJSON()
        object["progress"] = ["pct": 12.5]
        XCTAssertEqual(try decodeJob(object).progressFraction ?? -1, 0.125, accuracy: 0.0001)

        object["progress"] = ["fraction": 0.25]
        XCTAssertEqual(try decodeJob(object).progressFraction ?? -1, 0.25, accuracy: 0.0001)

        object["progress"] = ["note": "warming up"]
        let indeterminate = try decodeJob(object)
        XCTAssertNil(indeterminate.progressFraction)
        XCTAssertNil(indeterminate.progressText)
    }

    func testUnknownStateIsNeverActive() throws {
        var object = runningJobJSON()
        object["state"] = "PAUSED"
        let job = try decodeJob(object)
        XCTAssertEqual(job.status, .unknown)
        XCTAssertFalse(job.isActive)
        XCTAssertFalse(job.isTerminal)
    }

    // MARK: - Task detail integration

    func testWaitingJobsTaskDetailDecodesJobs() throws {
        var record = try fixtureResponse("running_detail")
        record["state"] = "RUNNING"
        record["stage"] = "WAITING_JOBS"
        record["codex_running"] = true
        record["current_activity"] = [
            "kind": "ENGINE_STAGE",
            "label": "Running job train (1/3)",
            "observed_at": "2026-12-09T01:01:23Z",
        ]
        record["jobs"] = [runningJobJSON()]

        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)

        XCTAssertEqual(task.state, "RUNNING")
        XCTAssertEqual(task.monitorStatus, .running)
        XCTAssertTrue(task.waitsOnJobs)
        XCTAssertEqual(task.jobs.count, 1)
        XCTAssertEqual(task.activeJobs.count, 1)
        XCTAssertEqual(task.statusLabel, "Running job train (1/3)")
        XCTAssertEqual(task.jobActivitySummary, "Running job train (1/3)")

        // The task stays in Active and therefore keeps the 2s polling cadence.
        XCTAssertTrue(MonitorView.active.matches(task.monitorStatus))
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: false), 2)
    }

    func testWaitingJobsFallsBackToLocalJobSummary() throws {
        var record = try fixtureResponse("running_detail")
        record["state"] = "RUNNING"
        record["stage"] = "WAITING_JOBS"
        record["current_activity"] = [
            "kind": "ENGINE_STAGE",
            "label": "Waiting for jobs",
            "observed_at": "2026-12-09T01:01:23Z",
        ]
        record["jobs"] = [runningJobJSON()]

        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)
        XCTAssertEqual(task.jobActivitySummary, "Running job train · 1/3 · segA · 33%")
        XCTAssertEqual(task.statusLabel, "Running job train · 1/3 · segA · 33%")
    }

    func testOlderServerWithoutJobsDecodesEmptyArray() throws {
        let record = try fixtureResponse("running_detail")
        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)

        XCTAssertTrue(task.jobs.isEmpty)
        XCTAssertFalse(task.waitsOnJobs)
        XCTAssertNil(task.jobActivitySummary)
        XCTAssertEqual(task.statusLabel, "Running")
    }

    func testNullJobsDecodeAsEmpty() throws {
        var record = try fixtureResponse("running_detail")
        record["jobs"] = NSNull()
        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)
        XCTAssertTrue(task.jobs.isEmpty)
    }
}
