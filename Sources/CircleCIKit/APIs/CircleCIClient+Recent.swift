//
//  CircleCIClient+Recent.swift
//  cirqueduci
//

import Foundation

/// A pipeline, its workflows, and the jobs that qualify for the activity view.
public struct PipelineActivity: Encodable {
    public let pipeline: Pipeline
    public let workflows: [Workflow]
    public let jobs: [Job]

    public init(pipeline: Pipeline, workflows: [Workflow], jobs: [Job] = []) {
        self.pipeline = pipeline
        self.workflows = workflows
        self.jobs = jobs
    }

    /// True while at least one job is running or queued.
    public var isActive: Bool {
        jobs.contains { $0.isRunningOrQueued }
    }

    /// The most recent job start or stop, with workflow and pipeline fallbacks.
    public var activityAt: Date? {
        jobs.compactMap { $0.stoppedAt ?? $0.startedAt }.max()
            ?? workflows.compactMap { $0.stoppedAt ?? $0.createdAt }.max()
            ?? pipeline.updatedAt ?? pipeline.createdAt
    }

    var isWaitingForApproval: Bool {
        jobs.contains(where: \.isApprovable) || (!isActive && workflows.contains { $0.status == .onHold })
    }

    var isPending: Bool {
        workflows.isEmpty && [.pending, .setupPending, .setup].contains(pipeline.state)
    }

    /// A compact rollup of the workflow statuses, most-active first, e.g.
    /// `2 running, 1 on_hold, 1 success`. `no workflows` when the pipeline
    /// matched no workflow filter (e.g. a bare tag push).
    public var workflowSummary: String {
        guard !workflows.isEmpty else { return "no workflows" }
        var counts: [String: Int] = [:]
        for workflow in workflows {
            counts[workflow.status.rawValue, default: 0] += 1
        }
        // Surface in-progress states first so "what's running" is obvious.
        let priority = ["running", "failing", "on_hold", "failed", "error",
                        "canceled", "unauthorized", "success", "not_run"]
        let ranked = priority.compactMap { status -> String? in
            guard let count = counts[status] else { return nil }
            return "\(count) \(status)"
        }
        let extras = counts.keys
            .filter { !priority.contains($0) }
            .sorted()
            .compactMap { status in counts[status].map { "\($0) \(status)" } }
        return (ranked + extras).joined(separator: ", ")
    }
}

extension Job {
    var isRunningOrQueued: Bool {
        type != .approval && (status == .running || status == .queued)
    }

    var isApprovalNotification: Bool {
        type == .build && name.hasPrefix("slack/approval-notification-")
    }
}

extension CircleCIClient {
    /// Scans the newest `maxPipelines` by creation and returns matches by descending
    /// pipeline number. Running and queued jobs have no age limit. Unless
    /// `onlyRunning` is set, includes recent finished jobs, approval waits, and
    /// pipelines still starting.
    public func recentActivity(projectSlug: String,
                               since: Date,
                               maxPipelines: Int = 50,
                               onlyRunning: Bool = false) async throws -> [PipelineActivity] {
        let pipelines = try await pipelines(projectSlug: projectSlug, limit: maxPipelines)

        // Each pipeline task makes one request at a time. Keep only a few in
        // flight to reduce scan time and limit pressure on the API.
        let concurrentPipelines = 6
        var activity = [PipelineActivity?](repeating: nil, count: pipelines.count)
        try await withThrowingTaskGroup(of: (Int, PipelineActivity?).self) { group in
            for (index, pipeline) in pipelines.enumerated() {
                if index >= concurrentPipelines, let (finishedIndex, result) = try await group.next() {
                    activity[finishedIndex] = result
                }
                group.addTask {
                    (index, try await self.activity(for: pipeline, since: since, onlyRunning: onlyRunning))
                }
            }
            for try await (index, result) in group {
                activity[index] = result
            }
        }
        return activity.compactMap { $0 }.sorted { lhs, rhs in
            let lhsNumber = lhs.pipeline.number ?? Int.min
            let rhsNumber = rhs.pipeline.number ?? Int.min
            if lhsNumber != rhsNumber { return lhsNumber > rhsNumber }
            return (lhs.activityAt ?? .distantPast) > (rhs.activityAt ?? .distantPast)
        }
    }

    private func activity(for pipeline: Pipeline, since: Date, onlyRunning: Bool) async throws -> PipelineActivity? {
        let workflows = try await workflows(pipelineId: pipeline.id)
        var matchingJobs: [Job] = []
        for workflow in workflows {
            try Task.checkCancellation()
            if workflow.status.isFinished {
                if onlyRunning { continue }
                if let stoppedAt = workflow.stoppedAt, stoppedAt < since { continue }
            }
            // An approval can keep a workflow on hold while another job runs.
            let jobs = try await jobs(workflowId: workflow.id)
            matchingJobs += jobs.filter { job in
                if job.isRunningOrQueued { return true }
                guard !onlyRunning else { return false }
                if job.isApprovable { return !workflow.status.isFinished }
                guard job.type != .approval, job.status.isFinished,
                      job.status != .notRun, let date = job.stoppedAt ?? job.startedAt else {
                    return false
                }
                return date >= since
            }
        }
        let orderedJobs = matchingJobs.sorted { $0.isRunningOrQueued && !$1.isRunningOrQueued }
        let row = PipelineActivity(pipeline: pipeline, workflows: workflows, jobs: orderedJobs)
        if row.isActive { return row }
        if onlyRunning { return nil }
        if matchingJobs.contains(where: { $0.type != .approval }) { return row }
        if (row.isWaitingForApproval || row.isPending), let activityAt = row.activityAt, activityAt >= since {
            return row
        }
        return nil
    }
}
