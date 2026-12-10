import XCTest
@testable import CircleCIKit

/// Coverage for paths not exercised by APITests: retry/backoff, rate-limit
/// exhaustion, the watch poll loop, artifact download (incl. its path-traversal
/// guard), and the remaining endpoints driven through the client + StubTransport.
final class ClientCoverageTests: XCTestCase {

    /// No real sleeping in retry tests.
    private func makeAPI(_ stub: StubTransport, token: String? = "test-token") -> CircleCIAPI {
        CircleCIAPI(transport: stub, token: token, minRetryDelay: 0, maxRetryDelay: 0)
    }

    private func makeClient(_ stub: StubTransport, token: String? = "test-token") -> CircleCIClient {
        CircleCIClient(api: makeAPI(stub, token: token))
    }

    // MARK: - Retry / backoff

    func testRetriesOn500ThenSucceeds() async throws {
        let stub = StubTransport().onSequence("/me", replies: [
            StubReply(status: 500, json: "{\"message\":\"server error\"}"),
            StubReply(status: 200, json: Fixtures.me)
        ])
        let api = makeAPI(stub)
        let result = await api.me()
        guard case .success(let me) = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(me.login, "adamwulf")
        XCTAssertEqual(stub.requests.count, 2, "one retry after the 500")
    }

    func testRateLimitExhaustionReturnsRateLimitError() async {
        let stub = StubTransport().on("/me", status: 429, json: "{\"message\":\"rate limited\"}")
        let api = makeAPI(stub)
        let result = await api.me()
        if case .failure(let error) = result, case .rateLimitExceeded = error {
            // expected
        } else {
            XCTFail("expected .rateLimitExceeded, got \(result)")
        }
        XCTAssertEqual(stub.requests.count, 4, "initial + 3 retries")
    }

    // MARK: - Watch a single job

    func testWaitForJobPollsUntilFinished() async throws {
        let running = """
        { "number": 89693, "name": "mac-release", "status": "running",
          "started_at": "2026-08-14T20:31:00.000Z" }
        """
        let success = """
        { "number": 89693, "name": "mac-release", "status": "success",
          "started_at": "2026-08-14T20:31:00.000Z", "stopped_at": "2026-08-14T20:40:00.000Z", "duration": 540000 }
        """
        let stub = StubTransport().onSequence("/job/", replies: [
            StubReply(json: running),
            StubReply(json: success)
        ])
        let client = makeClient(stub)

        var pollCount = 0
        let outcome = try await client.waitForJob(projectSlug: "gh/museapphq/Muse", jobNumber: 89693,
                                                  pollInterval: 0, timeout: 5) { _ in pollCount += 1 }
        XCTAssertEqual(pollCount, 2)
        guard case .finished(let job) = outcome else { return XCTFail("expected finished, got \(outcome)") }
        XCTAssertEqual(job.status, .success)
    }

    func testWaitForJobTimesOutWhileRunning() async throws {
        let running = """
        { "number": 89693, "name": "mac-release", "status": "running" }
        """
        let stub = StubTransport().on("/job/", json: running)
        let client = makeClient(stub)
        let outcome = try await client.waitForJob(projectSlug: "gh/museapphq/Muse", jobNumber: 89693,
                                                  pollInterval: 0, timeout: 0)
        guard case .timedOut(let job) = outcome else { return XCTFail("expected timedOut, got \(outcome)") }
        XCTAssertFalse(job.status.isFinished, "a still-running job must not be reported finished")
    }

    func testWaitForJobFinishIsNotMisclassifiedWhenCallbackBlocksPastDeadline() async throws {
        // The response arrives finished within budget, but the onPoll callback
        // blocks past the deadline. Classification uses the arrival time, so this
        // is a finish, not a timeout.
        let success = "{ \"number\": 1, \"name\": \"j\", \"status\": \"success\" }"
        let stub = StubTransport().on("/job/", json: success)
        let client = makeClient(stub)
        let outcome = try await client.waitForJob(projectSlug: "gh/museapphq/Muse", jobNumber: 1,
                                                  pollInterval: 0, timeout: 0.1) { _ in
            Thread.sleep(forTimeInterval: 0.25) // block the callback past the deadline
        }
        guard case .finished = outcome else {
            return XCTFail("an in-window finish must survive a slow callback, got \(outcome)")
        }
    }

    func testWaitForJobTimesOutWhenInitialPollReturnsAfterDeadline() async throws {
        // The very first poll takes longer than the whole timeout and returns
        // success. That completion arrived after the deadline, so it is a timeout.
        let success = "{ \"number\": 1, \"name\": \"j\", \"status\": \"success\" }"
        let stub = StubTransport().on(where: { $0.url.absoluteString.contains("/job/") }) { _ in
            StubReply(json: success, delay: 0.3)
        }
        let client = makeClient(stub)
        let outcome = try await client.waitForJob(projectSlug: "gh/museapphq/Muse", jobNumber: 1,
                                                  pollInterval: 0, timeout: 0.1)
        guard case .timedOut = outcome else {
            return XCTFail("a success observed only after the deadline must be a timeout, got \(outcome)")
        }
    }

    // MARK: - Recent activity overview

    func testRecentActivityFindsRunningJobInHeldWorkflow() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/pipeline/p-active/workflow", json: """
                { "items": [{ "id": "release", "name": "release", "status": "on_hold" }] }
                """)
            .on("/workflow/release/job", json: """
                { "items": [
                    { "id": "job", "name": "mac-release", "type": "build",
                      "status": "running", "job_number": 112132, "started_at": "2026-12-09T22:46:05.021Z" },
                    { "id": "job-2", "name": "mac-dmg", "type": "build",
                      "status": "running", "job_number": 112133 },
                    { "id": "queued", "name": "ios-beta", "type": "build",
                      "status": "queued", "job_number": 112134 },
                    { "id": "gate", "name": "approve-ios-release", "type": "approval",
                      "status": "on_hold", "started_at": "2026-12-09T22:40:00Z" },
                    { "id": "gate-2", "name": "approve-setapp-release", "type": "approval",
                      "status": "on_hold" },
                    { "id": "blocked", "name": "ios-release", "type": "build", "status": "blocked" }
                ] }
                """)
            .on("/pipeline/p-idle/workflow", json: """
                { "items": [{ "id": "idle", "name": "release", "status": "on_hold",
                              "created_at": "2026-12-09T22:35:00Z" }] }
                """)
            .on("/workflow/idle/job", json: """
                { "items": [
                    { "id": "gate", "name": "approve-mac-release", "type": "approval",
                      "status": "on_hold" },
                    { "id": "blocked", "name": "mac-release", "type": "build", "status": "blocked" }
                ] }
                """)
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [
                    { "id": "p-idle", "number": 21431, "state": "created", "created_at": "2026-12-09T22:35:00Z" },
                    { "id": "p-active", "number": 21430, "state": "created", "updated_at": "2026-12-09T21:58:40Z" }
                ] }
                """)
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since)
        XCTAssertEqual(activity.map(\.pipeline.id), ["p-idle", "p-active"])
        let waiting = try XCTUnwrap(activity.first)
        XCTAssertFalse(waiting.isActive)
        XCTAssertEqual(waiting.jobs.map(\.id), ["gate"])
        XCTAssertEqual(Array(waiting.tableValues.prefix(4)),
                       ["21431", "Waiting", "1 pending approval", "2026-12-09T22:35:00.000Z"])
        let row = try XCTUnwrap(activity.last)
        XCTAssertTrue(row.isActive)
        XCTAssertEqual(row.workflowSummary, "1 on_hold")
        XCTAssertEqual(row.jobs.map(\.id), ["job", "job-2", "queued", "gate", "gate-2"])
        let table = try OutputFormatter.render(activity, format: .table)
        XCTAssertTrue(table.contains("2 running, 1 queued, 2 pending approvals"))
        XCTAssertFalse(table.contains("mac-dmg"))
        XCTAssertFalse(table.contains("approve-setapp-release"))
        XCTAssertTrue(table.contains("2026-12-09T22:46:05.021Z"))

        struct ActivityJobs: Decodable {
            let jobs: [Job]
        }
        let json = try OutputFormatter.render(activity, format: .json)
        let jsonRows = try CircleCIJSON.decoder.decode([ActivityJobs].self, from: Data(json.utf8))
        let jsonl = try OutputFormatter.render(activity, format: .jsonl)
        let jsonlRows = try jsonl.split(separator: "\n").map { line in
            try CircleCIJSON.decoder.decode(ActivityJobs.self, from: Data(line.utf8))
        }
        for rows in [jsonRows, jsonlRows] {
            XCTAssertEqual(rows.map { $0.jobs.map(\.name) }, activity.map { $0.jobs.map(\.name) })
            XCTAssertEqual(rows.map { $0.jobs.map(\.jobNumber) }, activity.map { $0.jobs.map(\.jobNumber) })
        }
        XCTAssertEqual(try OutputFormatter.render(activity, format: .id), "p-idle\np-active")

        let running = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since,
                                                      onlyRunning: true)
        XCTAssertEqual(running.map(\.pipeline.id), ["p-active"])
        XCTAssertEqual(running.flatMap(\.jobs).map(\.id), ["job", "job-2", "queued"])
        XCTAssertEqual(running.map { $0.tableValues[2] }, ["2 running, 1 queued"])
    }

    func testRecentActivityShowsQueuedJobsAndOrdersByPipelineNumber() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/pipeline/p-new/workflow", json: """
                { "items": [{ "id": "new", "name": "test", "status": "success" }] }
                """)
            .on("/workflow/new/job", json: """
                { "items": [{ "id": "completed-new", "name": "test", "type": "build", "status": "success",
                    "started_at": "2026-12-09T21:55:00Z", "stopped_at": "2026-12-09T22:00:00Z" }] }
                """)
            .on("/pipeline/p-older/workflow", json: """
                { "items": [{ "id": "older", "name": "test", "status": "on_hold" }] }
                """)
            .on("/workflow/older/job", json: """
                { "items": [{ "id": "completed-older", "name": "test", "type": "build", "status": "failed",
                    "stopped_at": "2026-12-09T22:55:00Z" }] }
                """)
            .on("/pipeline/p-queued/workflow", json: """
                { "items": [{ "id": "queue", "name": "release", "status": "on_hold" }] }
                """)
            .on("/workflow/queue/job", json: """
                { "items": [
                    { "id": "sibling", "name": "prepare", "type": "build", "status": "success",
                      "stopped_at": "2026-12-09T22:25:00Z" },
                    { "id": "queued", "name": "release", "type": "build", "status": "queued" },
                    { "id": "old", "name": "old", "type": "build", "status": "success",
                      "stopped_at": "2026-12-09T21:59:59Z" },
                    { "id": "skipped", "name": "skipped", "type": "build", "status": "not_run",
                      "stopped_at": "2026-12-09T22:50:00Z" }
                ] }
                """)
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [
                    { "id": "p-new", "number": 3, "state": "created", "created_at": "2026-12-09T21:50:00Z" },
                    { "id": "p-older", "number": 2, "state": "created", "created_at": "2026-12-09T21:30:00Z" },
                    { "id": "p-queued", "number": 1, "state": "created", "created_at": "2026-12-08T22:00:00Z" }
                ] }
                """)
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since)
        XCTAssertEqual(activity.map(\.pipeline.id), ["p-new", "p-older", "p-queued"])
        XCTAssertEqual(activity.flatMap(\.jobs).map(\.id), ["completed-new", "completed-older", "queued", "sibling"])
        XCTAssertEqual(activity.map { $0.tableValues[1] }, ["Succeeded", "Waiting", "Queued"])
        XCTAssertEqual(activity.map { $0.tableValues[2] }, [
            "1 success", "awaiting approval, 1 failed", "1 queued, awaiting approval, 1 success"
        ])

        let running = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since,
                                                      onlyRunning: true)
        XCTAssertEqual(running.map(\.pipeline.id), ["p-queued"])
        XCTAssertEqual(running.flatMap(\.jobs).map(\.id), ["queued"])
    }

    func testRecentActivityShowsPendingAndNotificationOnlyPipelines() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [
                    { "id": "p-pending", "number": 4, "state": "pending", "created_at": "2026-12-09T22:01:00Z" },
                    { "id": "p-notify", "number": 3, "state": "created" },
                    { "id": "p-held", "number": 2, "state": "created" },
                    { "id": "p-old", "number": 1, "state": "created" }
                ] }
                """)
            .on("/pipeline/p-pending/workflow", json: "{ \"items\": [] }")
            .on("/pipeline/p-notify/workflow", json: """
                { "items": [{ "id": "notify", "name": "notify", "status": "success" }] }
                """)
            .on("/workflow/notify/job", json: """
                { "items": [
                    { "id": "n1", "name": "slack/approval-notification-1", "type": "build", "status": "success",
                      "stopped_at": "2026-12-09T22:30:00Z" },
                    { "id": "n2", "name": "slack/approval-notification-2", "type": "build", "status": "success",
                      "stopped_at": "2026-12-09T22:31:00Z" }
                ] }
                """)
            .on("/pipeline/p-held/workflow", json: """
                { "items": [{ "id": "held", "name": "release", "status": "on_hold" }] }
                """)
            .on("/workflow/held/job", json: """
                { "items": [
                    { "id": "gate", "name": "approve-release", "type": "approval", "status": "on_hold" },
                    { "id": "n3", "name": "slack/approval-notification-1", "type": "build", "status": "success",
                      "stopped_at": "2026-12-09T22:30:00Z" }
                ] }
                """)
            .on("/pipeline/p-old/workflow", json: """
                { "items": [{ "id": "old-hold", "name": "release", "status": "on_hold",
                              "created_at": "2026-12-09T21:59:59Z" }] }
                """)
            .on("/workflow/old-hold/job", json: """
                { "items": [{ "id": "old-gate", "name": "approve-release", "type": "approval", "status": "on_hold" }] }
                """)
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since)
        XCTAssertEqual(activity.map { Array($0.tableValues.prefix(4)) }, [
            ["4", "Pending", "waiting for workflows", "2026-12-09T22:01:00.000Z"],
            ["3", "Notifications", "2 notifications", "2026-12-09T22:31:00.000Z"],
            ["2", "Waiting", "1 pending approval, 1 notification", "2026-12-09T22:30:00.000Z"]
        ])
        XCTAssertEqual(PipelineActivity.tableColumns, ["NUMBER", "STATUS", "DETAILS", "LAST ACTIVITY", "BRANCH/TAG", "ID"])
    }

    func testRecentActivityScopesApprovalWaitsToTheirWorkflow() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [
                    { "id": "p-approvals", "number": 2, "state": "created" },
                    { "id": "p-notify", "number": 1, "state": "created" }
                ] }
                """)
            .on("/pipeline/p-approvals/workflow", json: """
                { "items": [
                    { "id": "old", "name": "old", "status": "on_hold", "created_at": "2026-12-09T20:01:00Z" },
                    { "id": "new", "name": "new", "status": "on_hold", "created_at": "2026-12-09T22:03:00Z" }
                ] }
                """)
            .on("/workflow/old/job", json: """
                { "items": [{ "id": "old-gate", "name": "approve-old", "type": "approval", "status": "on_hold",
                              "started_at": "2026-12-09T20:10:00Z" }] }
                """)
            .on("/workflow/new/job", json: """
                { "items": [{ "id": "new-gate", "name": "approve-new", "type": "approval", "status": "on_hold" }] }
                """)
            .on("/pipeline/p-notify/workflow", json: """
                { "items": [
                    { "id": "notify", "name": "notify", "status": "on_hold", "created_at": "2026-12-09T22:09:00Z" },
                    { "id": "earlier", "name": "notify", "status": "on_hold", "created_at": "2026-12-09T22:05:00Z" }
                ] }
                """)
            .on("/workflow/notify/job", json: """
                { "items": [{ "id": "notify-job", "name": "slack/approval-notification-1", "type": "build",
                              "status": "running", "job_number": 101 }] }
                """)
            .on("/workflow/earlier/job", json: """
                { "items": [{ "id": "previous-gate", "name": "approve-earlier", "type": "approval", "status": "on_hold" }] }
                """)
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since)
        XCTAssertEqual(activity.map { Array($0.tableValues.prefix(4)) }, [
            ["2", "Waiting", "1 pending approval", "2026-12-09T22:03:00.000Z"],
            ["1", "Waiting", "1+ pending approvals, 1 running notification",
             "2026-12-09T22:09:00.000Z"]
        ])

        let running = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since, onlyRunning: true)
        XCTAssertEqual(running.map { Array($0.tableValues.prefix(3)) }, [
            ["1", "Notifications", "1 running notification"]
        ])
    }

    func testRecentActivityUsesOlderBuildOutcomesForStatus() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [
                    { "id": "p-failed", "number": 2, "state": "created" },
                    { "id": "p-mixed", "number": 1, "state": "created" }
                ] }
                """)
            .on("/pipeline/p-failed/workflow", json: """
                { "items": [
                    { "id": "failed", "name": "failed", "status": "failed", "stopped_at": "2026-12-09T22:01:00Z" },
                    { "id": "active-notify", "name": "notify", "status": "running" }
                ] }
                """)
            .on("/workflow/failed/job", json: """
                { "items": [
                    { "id": "a", "name": "build", "type": "build", "status": "failed",
                      "stopped_at": "2026-12-09T21:59:00Z" },
                    { "id": "b", "name": "test", "type": "build", "status": "success",
                      "stopped_at": "2026-12-09T22:01:00Z" }
                ] }
                """)
            .on("/workflow/active-notify/job", json: """
                { "items": [{ "id": "e", "name": "slack/approval-notification-1", "type": "build",
                              "status": "running", "job_number": 101 }] }
                """)
            .on("/pipeline/p-mixed/workflow", json: """
                { "items": [
                    { "id": "older-build", "name": "build", "status": "success", "stopped_at": "2026-12-09T21:59:00Z" },
                    { "id": "notify", "name": "notify", "status": "success", "stopped_at": "2026-12-09T22:01:00Z" }
                ] }
                """)
            .on("/workflow/older-build/job", json: """
                { "items": [{ "id": "c", "name": "build", "type": "build", "status": "success",
                              "stopped_at": "2026-12-09T21:59:00Z" }] }
                """)
            .on("/workflow/notify/job", json: """
                { "items": [{ "id": "d", "name": "slack/approval-notification-1", "type": "build", "status": "success",
                              "stopped_at": "2026-12-09T22:01:00Z" }] }
                """)
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since)
        XCTAssertEqual(activity.map { Array($0.tableValues.prefix(3)) }, [
            ["2", "Failed", "1 success, 1 running notification"],
            ["1", "Succeeded", "1 notification"]
        ])
        XCTAssertEqual(activity.flatMap(\.jobs).map(\.id), ["e", "b", "d"])

        let running = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since, onlyRunning: true)
        XCTAssertEqual(running.map { Array($0.tableValues.prefix(3)) }, [
            ["2", "Failed", "1 running notification"]
        ])
        XCTAssertEqual(running.flatMap(\.jobs).map(\.id), ["e"])
    }

    func testRecentActivityUsesLatestWorkflowAttemptForStatus() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [
                    { "id": "p-rerun", "number": 2, "state": "created" },
                    { "id": "p-starting-rerun", "number": 1, "state": "created" }
                ] }
                """)
            .on("/pipeline/p-rerun/workflow", json: """
                { "items": [
                    { "id": "original", "name": "test", "status": "failed", "created_at": "2026-12-09T21:40:00Z",
                      "stopped_at": "2026-12-09T21:55:00Z" },
                    { "id": "successful-attempt", "name": "test", "status": "success", "created_at": "2026-12-09T22:02:00Z",
                      "stopped_at": "2026-12-09T22:03:00Z" },
                    { "id": "failed-attempt", "name": "test", "status": "failed", "created_at": "2026-12-09T21:58:00Z",
                      "stopped_at": "2026-12-09T22:01:00Z" },
                    { "id": "held-attempt", "name": "test", "status": "on_hold", "created_at": "2026-12-09T22:01:30Z" }
                ] }
                """)
            .on("/workflow/failed-attempt/job", json: """
                { "items": [{ "id": "a", "name": "test", "type": "build", "status": "failed",
                              "stopped_at": "2026-12-09T22:01:00Z" }] }
                """)
            .on("/workflow/successful-attempt/job", json: """
                { "items": [{ "id": "b", "name": "test", "type": "build", "status": "success",
                              "stopped_at": "2026-12-09T22:03:00Z" }] }
                """)
            .on("/workflow/held-attempt/job", json: """
                { "items": [{ "id": "gate", "name": "approve-test", "type": "approval", "status": "on_hold" }] }
                """)
            .on("/pipeline/p-starting-rerun/workflow", json: """
                { "items": [
                    { "id": "notify", "name": "release", "status": "canceled", "created_at": "2026-12-09T22:04:00Z",
                      "stopped_at": "2026-12-09T22:06:00Z" },
                    { "id": "starting", "name": "release", "status": "running", "created_at": "2026-12-09T22:07:00Z" }
                ] }
                """)
            .on("/workflow/notify/job", json: """
                { "items": [{ "id": "n", "name": "slack/approval-notification-1", "type": "build", "status": "success",
                              "stopped_at": "2026-12-09T22:05:00Z" }] }
                """)
            .on("/workflow/starting/job", json: "{ \"items\": [] }")
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since)
        XCTAssertEqual(activity.map { Array($0.tableValues.prefix(3)) }, [
            ["2", "Succeeded", "1 pending approval, 1 failed, 1 success"],
            ["1", "-", "1 notification"]
        ])
        XCTAssertFalse(stub.requests.contains { $0.url.path == "/api/v2/workflow/original/job" })
    }

    func testRecentActivityPaginatesPipelinesAndJobsWithinScanCap() async throws {
        let since = try XCTUnwrap(CircleCIDate.parse("2026-12-09T22:00:00Z"))
        let stub = StubTransport()
            .on("/project/gh/museapphq/Muse/pipeline?page-token=more", json: """
                { "items": [{ "id": "p-active", "state": "created" }, { "id": "p-beyond", "state": "created" }] }
                """)
            .on("/project/gh/museapphq/Muse/pipeline", json: """
                { "items": [{ "id": "p-old", "state": "created" }, { "id": "p-tag", "state": "created" }],
                  "next_page_token": "more" }
                """)
            .on("/pipeline/p-old/workflow", json: """
                { "items": [{ "id": "old", "name": "test", "status": "success",
                    "stopped_at": "2026-12-09T21:00:00Z" }] }
                """)
            .on("/pipeline/p-tag/workflow", json: "{ \"items\": [] }")
            .on("/pipeline/p-active/workflow", json: """
                { "items": [{ "id": "active", "name": "release", "status": "running" }] }
                """)
            .on("/workflow/active/job?page-token=jobs", json: """
                { "items": [{ "id": "running", "name": "release", "type": "build",
                    "status": "running", "started_at": "2026-12-09T21:00:00Z" }] }
                """)
            .on("/workflow/active/job", json: """
                { "items": [], "next_page_token": "jobs" }
                """)
        let client = makeClient(stub)
        let activity = try await client.recentActivity(projectSlug: "gh/museapphq/Muse", since: since,
                                                       maxPipelines: 3)
        XCTAssertEqual(activity.map(\.pipeline.id), ["p-active"])
        XCTAssertEqual(activity.flatMap(\.jobs).map(\.id), ["running"])
        XCTAssertFalse(stub.requests.contains { $0.url.path == "/api/v2/workflow/old/job" })
        XCTAssertFalse(stub.requests.contains { $0.url.path.contains("p-beyond") })
    }

    // MARK: - Exit-code semantics

    func testJobFailureClassificationTreatsNotRunAsAPass() throws {
        // `watch` exits 1 only on a genuine failure. A skipped (not_run) or
        // superseded (retried) job is a pass, not a failure.
        XCTAssertFalse(JobStatus.notRun.isFailure)
        XCTAssertFalse(JobStatus.retried.isFailure)
        XCTAssertFalse(JobStatus.success.isFailure)
        XCTAssertTrue(JobStatus.failed.isFailure)
        XCTAssertTrue(JobStatus.timedout.isFailure)
        XCTAssertTrue(JobStatus.canceled.isFailure)
        XCTAssertTrue(JobStatus.infrastructureFail.isFailure)
    }

    // MARK: - Timeout is honored, not rounded up to the poll interval

    func testWaitForJobReturnsByDeadlineNotFullInterval() async throws {
        let running = "{ \"number\": 1, \"name\": \"j\", \"status\": \"running\" }"
        let stub = StubTransport().on("/job/", json: running)
        let client = makeClient(stub)

        let start = Date()
        let outcome = try await client.waitForJob(projectSlug: "gh/museapphq/Muse", jobNumber: 1,
                                                  pollInterval: 10, timeout: 0.2)
        let elapsed = Date().timeIntervalSince(start)
        guard case .timedOut = outcome else { return XCTFail("expected timedOut, got \(outcome)") }
        XCTAssertLessThan(elapsed, 3, "must return near the 0.2s timeout, not sleep the 10s interval")
    }

    func testWaitForJobReportsTimeoutWhenCompletionIsObservedAfterDeadline() async throws {
        // First poll: fast, still running. Second poll: returns success, but only
        // after a delay (slow request / retry backoff) that lands past the
        // deadline. That late completion must not mask the timeout.
        let running = "{ \"number\": 1, \"name\": \"j\", \"status\": \"running\" }"
        let success = "{ \"number\": 1, \"name\": \"j\", \"status\": \"success\" }"
        var call = 0
        let stub = StubTransport().on(where: { $0.url.absoluteString.contains("/job/") }) { _ in
            call += 1
            return call == 1 ? StubReply(json: running) : StubReply(json: success, delay: 0.3)
        }
        let client = makeClient(stub)

        let outcome = try await client.waitForJob(projectSlug: "gh/museapphq/Muse", jobNumber: 1,
                                                  pollInterval: 0, timeout: 0.1)
        guard case .timedOut = outcome else {
            return XCTFail("a success seen only after the deadline must be a timeout, got \(outcome)")
        }
    }

    // MARK: - Artifact download + traversal guard

    func testDownloadArtifactsWritesFiles() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stub = StubTransport()
            .on("/artifacts", json: Fixtures.artifactsPage)
            .on("output.circle-artifacts.com", json: "BINARY-CONTENT")
        let client = makeClient(stub)

        let downloaded = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse",
                                                            jobNumber: 40796, to: tempDir).downloaded
        XCTAssertEqual(downloaded.count, 2)
        let resultsFile = tempDir.appendingPathComponent("test-results/results.xml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: resultsFile.path))
        XCTAssertEqual(try String(contentsOf: resultsFile, encoding: .utf8), "BINARY-CONTENT")
    }

    func testDownloadArtifactsMatchSelectsOneByFullPath() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stub = StubTransport()
            .on("/artifacts", json: Fixtures.artifactsPage)
            .on("output.circle-artifacts.com", json: "BINARY-CONTENT")
        let client = makeClient(stub)

        let downloaded = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse", jobNumber: 40796,
                                                            to: tempDir, match: "build/app.zip").downloaded
        XCTAssertEqual(downloaded.map { $0.path }, ["build/app.zip"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("build/app.zip").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("test-results/results.xml").path))
    }

    func testDownloadArtifactsMatchSubstringSelectsMany() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let stub = StubTransport()
            .on("/artifacts", json: Fixtures.artifactsPage)
            .on("output.circle-artifacts.com", json: "BINARY-CONTENT")
        let client = makeClient(stub)

        // "/" appears in both fixture paths.
        let many = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse", jobNumber: 40796,
                                                      to: tempDir, match: "/")
        XCTAssertEqual(many.downloaded.count, 2)

        let none = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse", jobNumber: 40796,
                                                      to: tempDir, match: "nope")
        XCTAssertTrue(none.downloaded.isEmpty)
        XCTAssertTrue(none.skipped.isEmpty)
    }

    func testDownloadArtifactsSanitizesTraversalPaths() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let evilArtifacts = """
        { "items": [
          { "path": "/../../etc/evil.txt", "node_index": 0,
            "url": "https://output.circle-artifacts.com/abc/evil.txt" }
        ], "next_page_token": null }
        """
        let stub = StubTransport()
            .on("/artifacts", json: evilArtifacts)
            .on("output.circle-artifacts.com", json: "PWNED")
        let client = makeClient(stub)

        let downloaded = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse",
                                                            jobNumber: 1, to: tempDir).downloaded
        XCTAssertEqual(downloaded.count, 1)
        // The written file must stay INSIDE the target directory.
        let destination = downloaded[0].localURL.standardizedFileURL.path
        XCTAssertTrue(destination.hasPrefix(tempDir.standardizedFileURL.path),
                      "artifact escaped the target directory: \(destination)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/etc/evil.txt"))
    }

    func testDownloadArtifactsIntoExistingPrivateDirectory() async throws {
        // Foundation's standardizedFileURL drops a leading "/private" only when
        // the shorter path exists on disk. Here the directory exists (as after an
        // earlier download) but the new files do not, so the two paths used to
        // standardize differently and every new artifact was skipped.
        let tempDir = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let stub = StubTransport()
            .on("/artifacts", json: Fixtures.artifactsPage)
            .on("output.circle-artifacts.com", json: "BINARY-CONTENT")
        let client = makeClient(stub)

        let result = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse",
                                                        jobNumber: 40796, to: tempDir)
        XCTAssertEqual(result.downloaded.count, 2)
        XCTAssertTrue(result.skipped.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("test-results/results.xml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("build/app.zip").path))
    }

    // MARK: - Remaining endpoints through the client

    func testFollowedProjectsThroughClient() async throws {
        let stub = StubTransport().on("/api/v1.1/projects", json: Fixtures.followedProjects)
        let client = makeClient(stub)
        let projects = try await client.followedProjects()
        XCTAssertEqual(projects.first?.slug, "gh/museapphq/Muse")
        XCTAssertTrue(stub.requests.first?.url.absoluteString.hasSuffix("/api/v1.1/projects") ?? false)
    }

    func testCollaborationsThroughClient() async throws {
        let stub = StubTransport().on("/me/collaborations", json: Fixtures.collaborations)
        let client = makeClient(stub)
        let collaborations = try await client.collaborations()
        XCTAssertEqual(collaborations.first?.slug, "gh/museapphq")
    }

    func testProjectThroughClient() async throws {
        let stub = StubTransport().on("/project/", json: Fixtures.project)
        let client = makeClient(stub)
        let project = try await client.project(slug: "gh/museapphq/Muse")
        XCTAssertEqual(project.name, "Muse")
    }

    func testJobDetailThroughClient() async throws {
        let stub = StubTransport().on("/job/", json: Fixtures.jobDetail)
        let client = makeClient(stub)
        let detail = try await client.jobDetail(projectSlug: "gh/museapphq/Muse", jobNumber: 40796)
        XCTAssertEqual(detail.number, 40796)
        XCTAssertEqual(detail.status, .success)
    }

    func testTestsThroughClient() async throws {
        let stub = StubTransport().on("/tests", json: Fixtures.testsPage)
        let client = makeClient(stub)
        let results = try await client.tests(projectSlug: "gh/museapphq/Muse", jobNumber: 40796)
        XCTAssertEqual(results.first?.classname, "FooTests")
    }

    func testCancelAndRerunThroughClient() async throws {
        let cancelStub = StubTransport().on("/cancel", method: "POST", json: Fixtures.approveAccepted)
        let cancel = try await makeClient(cancelStub).cancelWorkflow(id: "wf-1")
        XCTAssertEqual(cancel.message, "Accepted.")
        XCTAssertEqual(cancelStub.requests.first?.method, "POST")

        let rerunStub = StubTransport().on("/rerun", method: "POST", json: "{\"message\":\"Rerunning.\"}")
        let rerun = try await makeClient(rerunStub).rerunWorkflow(id: "wf-1")
        XCTAssertEqual(rerun.message, "Rerunning.")
    }

    // MARK: - Security / correctness fixes

    func testTokenNotSentToLookalikeHost() async throws {
        // A host that merely ends in "circleci.com" (evilcircleci.com) must NOT
        // receive the Circle-Token.
        let stub = StubTransport().on("evilcircleci.com", json: "{}")
        let api = makeAPI(stub)
        let url = try XCTUnwrap(URL(string: "https://evilcircleci.com/steal"))
        _ = await api.downloadData(from: url)
        XCTAssertNil(stub.requests.first?.headers["Circle-Token"])
    }

    func testTokenSentToArtifactSubdomain() async throws {
        let stub = StubTransport().on("output.circle-artifacts.com", json: "bytes")
        let api = makeAPI(stub)
        let url = try XCTUnwrap(URL(string: "https://output.circle-artifacts.com/abc/app.zip"))
        _ = await api.downloadData(from: url)
        XCTAssertEqual(stub.requests.first?.headers["Circle-Token"], "test-token")
    }

    func testPlusIsPercentEncodedInQuery() async throws {
        let stub = StubTransport().on("/pipeline", json: Fixtures.pipelinesPage)
        let api = makeAPI(stub)
        _ = await api.pipelines(projectSlug: "gh/museapphq/Muse", branch: "feature+plus", pageToken: nil)
        let url = try XCTUnwrap(stub.requests.first?.url.absoluteString)
        XCTAssertTrue(url.contains("feature%2Bplus"), "\"+\" must be encoded as %2B; got \(url)")
        XCTAssertFalse(url.contains("feature+plus"), "raw \"+\" would be read as a space by the server")
    }

    func testPageTokenWithPlusIsEncoded() async throws {
        // First page returns a next_page_token containing "+"; the follow-up
        // request must send it percent-encoded, not as a literal "+".
        let firstPage = """
        { "items": [ { "id": "p1", "errors": [], "state": "created", "created_at": "2026-08-14T23:40:50.978Z" } ],
          "next_page_token": "a+b/c" }
        """
        let stub = StubTransport().on(where: { $0.url.absoluteString.contains("/pipeline") }) { request in
            request.url.absoluteString.contains("page-token")
                ? StubReply(json: Fixtures.pipelinesPage2)
                : StubReply(json: firstPage)
        }
        let client = makeClient(stub)
        _ = try await client.pipelines(projectSlug: "gh/museapphq/Muse")
        let secondURL = try XCTUnwrap(stub.requests.dropFirst().first?.url.absoluteString)
        XCTAssertTrue(secondURL.contains("a%2Bb"), "page-token \"+\" must be encoded; got \(secondURL)")
    }

    func testLimitZeroReturnsEmptyWithoutFetching() async throws {
        let stub = StubTransport().on("/pipeline", json: Fixtures.pipelinesPage)
        let client = makeClient(stub)
        let pipelines = try await client.pipelines(projectSlug: "gh/museapphq/Muse", limit: 0)
        XCTAssertTrue(pipelines.isEmpty)
        XCTAssertTrue(stub.requests.isEmpty, "limit 0 should fetch nothing")
    }

    func testTraversalBypassPatternStaysInsideDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // "....//evil.txt" defeats a naive "../"-strip; component filtering must
        // still keep it inside the target directory.
        let evil = """
        { "items": [ { "path": "....//evil.txt", "node_index": 0,
          "url": "https://output.circle-artifacts.com/abc/evil.txt" } ], "next_page_token": null }
        """
        let stub = StubTransport()
            .on("/artifacts", json: evil)
            .on("output.circle-artifacts.com", json: "PWNED")
        let client = makeClient(stub)
        let downloaded = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse", jobNumber: 1, to: tempDir).downloaded
        XCTAssertEqual(downloaded.count, 1)
        for item in downloaded {
            XCTAssertTrue(item.localURL.standardizedFileURL.path.hasPrefix(tempDir.standardizedFileURL.path),
                          "artifact escaped: \(item.localURL.path)")
        }
    }

    func testDownloadArtifactsReportsSkippedArtifactsWithReason() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("artifacts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // One artifact per skip reason, plus one that downloads. "..\u0000"
        // passes the component filter, but Foundation drops the NUL, so the
        // destination becomes "<root>/.." and only the guard stops it.
        let mixed = """
        { "items": [
          { "path": "build/app.zip", "node_index": 0,
            "url": "https://output.circle-artifacts.com/abc/app.zip" },
          { "path": "build/no-url.txt", "node_index": 0, "url": "" },
          { "path": "../..", "node_index": 0,
            "url": "https://output.circle-artifacts.com/abc/empty" },
          { "path": "..\\u0000", "node_index": 0,
            "url": "https://output.circle-artifacts.com/abc/outside" }
        ], "next_page_token": null }
        """
        let stub = StubTransport()
            .on("/artifacts", json: mixed)
            .on("output.circle-artifacts.com", json: "BINARY-CONTENT")
        let client = makeClient(stub)

        let result = try await client.downloadArtifacts(projectSlug: "gh/museapphq/Muse", jobNumber: 1, to: tempDir)
        XCTAssertEqual(result.downloaded.map { $0.path }, ["build/app.zip"])
        XCTAssertEqual(result.skipped.map { $0.path }, ["build/no-url.txt", "../..", "..\u{0000}"])
        XCTAssertEqual(result.skipped.map { $0.reason }, [.invalidURL, .emptyPath, .outsideDirectory])
    }
}
