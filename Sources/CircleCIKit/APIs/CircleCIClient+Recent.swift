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

    /// The most recent observed start or stop of a job in this view.
    public var activityAt: Date? {
        jobs.compactMap { $0.stoppedAt ?? $0.startedAt }.max()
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
}

extension CircleCIClient {
    /// Scans the newest `maxPipelines` by creation. Includes running and queued
    /// jobs regardless of age, plus jobs that started or stopped at or after
    /// `since` unless `onlyRunning` is set. Approval jobs are excluded.
    public func recentActivity(projectSlug: String,
                               since: Date,
                               maxPipelines: Int = 50,
                               onlyRunning: Bool = false) async throws -> [PipelineActivity] {
        let pipelines = try await pipelines(projectSlug: projectSlug, limit: maxPipelines)

        var activity: [PipelineActivity] = []
        for pipeline in pipelines {
            let workflows = try await self.workflows(pipelineId: pipeline.id)
            var matchingJobs: [Job] = []
            for workflow in workflows {
                if workflow.status.isFinished {
                    if onlyRunning { continue }
                    if let stoppedAt = workflow.stoppedAt, stoppedAt < since { continue }
                }
                // An approval can keep a workflow on hold while another job runs.
                let jobs = try await self.jobs(workflowId: workflow.id)
                matchingJobs += jobs.filter { job in
                    if job.isRunningOrQueued { return true }
                    guard !onlyRunning, job.type != .approval, job.status.isFinished,
                          job.status != .notRun, let date = job.stoppedAt ?? job.startedAt else {
                        return false
                    }
                    return date >= since
                }
            }
            if !matchingJobs.isEmpty {
                activity.append(PipelineActivity(pipeline: pipeline, workflows: workflows, jobs: matchingJobs))
            }
        }
        return activity.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return (lhs.activityAt ?? .distantPast) > (rhs.activityAt ?? .distantPast)
        }
    }
}
