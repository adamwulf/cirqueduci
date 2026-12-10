//
//  CircleCIClient+Recent.swift
//  cirqueduci
//

import Foundation

enum ApprovalWait {
    case none
    case named
    case includesUnnamed
}

/// A pipeline, its workflows, and the jobs that qualify for the activity view.
public struct PipelineActivity: Encodable {
    public let pipeline: Pipeline
    public let workflows: [Workflow]
    public let jobs: [Job]
    let jobsForStatus: [Job]
    let approvalWait: ApprovalWait

    private enum CodingKeys: String, CodingKey {
        case pipeline, workflows, jobs
    }

    public init(pipeline: Pipeline, workflows: [Workflow], jobs: [Job] = []) {
        let approvalWait: ApprovalWait
        if jobs.contains(where: \.isApprovable) {
            approvalWait = .named
        } else {
            approvalWait = workflows.contains { $0.status == .onHold } ? .includesUnnamed : .none
        }
        self.init(pipeline: pipeline, workflows: workflows, jobs: jobs, jobsForStatus: jobs, approvalWait: approvalWait)
    }

    init(pipeline: Pipeline, workflows: [Workflow], jobs: [Job], jobsForStatus: [Job], approvalWait: ApprovalWait) {
        self.pipeline = pipeline
        self.workflows = workflows
        self.jobs = jobs
        self.jobsForStatus = jobsForStatus
        self.approvalWait = approvalWait
    }

    /// True while at least one job is running or queued.
    public var isActive: Bool {
        jobs.contains { $0.isRunningOrQueued }
    }

    /// The most recent job start or stop, with workflow and pipeline fallbacks.
    public var activityAt: Date? {
        jobs.compactMap(\.activityAt).max()
            ?? workflows.compactMap { $0.stoppedAt ?? $0.createdAt }.max()
            ?? pipeline.updatedAt ?? pipeline.createdAt
    }

    var isPending: Bool {
        workflows.isEmpty && pipeline.state.isStarting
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

    var activityAt: Date? { stoppedAt ?? startedAt }

    var isCompletedWork: Bool {
        type != .approval && status.isFinished && status != .notRun
    }
}

private extension PipelineState {
    var isStarting: Bool { self == .pending || self == .setupPending || self == .setup }
}

private struct WorkflowKey: Hashable {
    let name: String
    let tag: String?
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
        let pipelineActivity = pipeline.updatedAt ?? pipeline.createdAt
        // CircleCI assigns a new workflow ID to a rerun. Use the latest attempt
        // of each workflow for status, keeping recent jobs from all attempts.
        let attemptsByWorkflow = Dictionary(grouping: workflows) { WorkflowKey(name: $0.name, tag: $0.tag) }
        let currentWorkflowIDs = Set(attemptsByWorkflow.values.flatMap { attempts in
            let latest = attempts.compactMap(\.createdAt).max()
            return attempts.filter { $0.createdAt == nil || $0.createdAt == latest }.map(\.id)
        })
        var deferredStatusWorkflows: [Workflow] = []
        var matchingJobs: [Job] = []
        var jobsForStatus: [Job] = []
        var approvalWait = ApprovalWait.none
        for workflow in workflows {
            try Task.checkCancellation()
            let isCurrent = currentWorkflowIDs.contains(workflow.id)
            let stoppedBeforeWindow = workflow.stoppedAt.map { $0 < since } == true
            if workflow.status.isFinished && (onlyRunning || stoppedBeforeWindow) {
                if isCurrent { deferredStatusWorkflows.append(workflow) }
                continue
            }
            let jobs = try await jobs(workflowId: workflow.id)
            if isCurrent { jobsForStatus += jobs }
            matchingJobs += jobs.filter(\.isRunningOrQueued)
            if onlyRunning { continue }

            matchingJobs += jobs.filter { job in
                guard job.isCompletedWork, let activityAt = job.activityAt else { return false }
                return activityAt >= since
            }

            // Scope the approval window to its workflow. Gates can lack timestamps,
            // and CircleCI can report a hold before it returns the gate jobs.
            let approvals = jobs.filter(\.isApprovable)
            if !workflow.status.isFinished && (workflow.status == .onHold || !approvals.isEmpty) {
                let activityAt = [workflow.createdAt, jobs.compactMap(\.activityAt).max()].compactMap { $0 }.max()
                    ?? pipelineActivity
                guard let activityAt, activityAt >= since else { continue }
                matchingJobs += approvals
                if isCurrent {
                    if approvals.isEmpty {
                        approvalWait = .includesUnnamed
                    } else if approvalWait == .none {
                        approvalWait = .named
                    }
                }
            }
        }

        let isRecentlyStarting = !onlyRunning && workflows.isEmpty && pipeline.state.isStarting
            && pipelineActivity.map { $0 >= since } == true
        guard !matchingJobs.isEmpty || approvalWait != .none || isRecentlyStarting else { return nil }

        // Completed jobs can still determine the status of a qualifying pipeline
        // when it has no active build or approval wait.
        let hasActiveBuild = jobsForStatus.contains { $0.isRunningOrQueued && !$0.isApprovalNotification }
        if approvalWait == .none && !hasActiveBuild {
            for workflow in deferredStatusWorkflows {
                try Task.checkCancellation()
                jobsForStatus += try await jobs(workflowId: workflow.id).filter(\.isCompletedWork)
            }
        }
        let orderedJobs = matchingJobs.sorted { $0.isRunningOrQueued && !$1.isRunningOrQueued }
        return PipelineActivity(pipeline: pipeline, workflows: workflows, jobs: orderedJobs,
                                jobsForStatus: jobsForStatus, approvalWait: approvalWait)
    }
}
