//
//  Rows.swift
//  cirqueduci
//
//  CircleCIRow conformances — table columns / id for each listable model. Kept
//  separate so the model files stay focused on decoding.
//

import Foundation

private func short(_ date: Date?) -> String {
    guard let date = date else { return "-" }
    return CircleCIDate.string(from: date)
}

private func nonEmpty(_ value: String?) -> String {
    guard let value = value, !value.isEmpty else { return "-" }
    return value
}

extension FollowedProject: CircleCIRow {
    public static var tableColumns: [String] { ["SLUG", "REPO", "FOLLOWING", "DEFAULT_BRANCH"] }
    public var tableValues: [String] {
        [slug, "\(username)/\(reponame)", (following ?? false) ? "yes" : "no", nonEmpty(defaultBranch)]
    }
    public var idValue: String { slug }
}

extension Project: CircleCIRow {
    public static var tableColumns: [String] { ["SLUG", "NAME", "ORG", "DEFAULT_BRANCH"] }
    public var tableValues: [String] {
        [slug, name, nonEmpty(organizationName), nonEmpty(vcsInfo?.defaultBranch)]
    }
    public var idValue: String { id }
}

extension Pipeline: CircleCIRow {
    public static var tableColumns: [String] { ["NUMBER", "STATE", "BRANCH", "REVISION", "CREATED", "ID"] }
    public var tableValues: [String] {
        [
            number.map(String.init) ?? "-",
            state.rawValue,
            nonEmpty(vcs?.branch ?? vcs?.tag),
            String((vcs?.revision ?? "").prefix(8)),
            short(createdAt),
            id
        ]
    }
    public var idValue: String { id }
}

extension PipelineActivity: CircleCIRow {
    public static var tableColumns: [String] { ["NUMBER", "STATUS", "DETAILS", "LAST ACTIVITY", "BRANCH/TAG", "ID"] }
    public var tableValues: [String] {
        let notifications = jobs.filter(\.isApprovalNotification)
        return [
            pipeline.number.map(String.init) ?? "-",
            status(hasNotifications: !notifications.isEmpty),
            details(notifications: notifications),
            short(activityAt),
            nonEmpty(pipeline.vcs?.branch ?? pipeline.vcs?.tag),
            pipeline.id
        ]
    }

    private func status(hasNotifications: Bool) -> String {
        let buildJobs = jobsForStatus.filter { !$0.isApprovalNotification && ($0.isRunningOrQueued || $0.isCompletedWork) }
        if buildJobs.contains(where: { $0.status == .running }) { return "Running" }
        if buildJobs.contains(where: { $0.status == .queued }) { return "Queued" }
        if isWaitingForApproval { return "Waiting" }
        if isPending { return "Pending" }
        if buildJobs.isEmpty && hasNotifications { return "Notifications" }
        if buildJobs.contains(where: { $0.status.isFailure && $0.status != .canceled }) { return "Failed" }
        if buildJobs.contains(where: { $0.status == .canceled }) { return "Canceled" }
        if buildJobs.contains(where: { $0.status == .success }) { return "Succeeded" }
        return "Finished"
    }

    private func details(notifications: [Job]) -> String {
        let active = jobs.filter(\.isRunningOrQueued).map { job in
            let number = job.jobNumber.map { " #\($0)" } ?? ""
            return "\(job.name)\(number) (\(job.status))"
        }
        let approvals = jobs.filter(\.isApprovable).map { "approval: \($0.name)" }
        let completed = Dictionary(grouping: jobs.filter { $0.isCompletedWork && !$0.isApprovalNotification }, by: \.status)
        let counts = completed.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.value.count) \($0.key)" }
        let notificationCounts = Dictionary(grouping: notifications.filter(\.isCompletedWork), by: \.status)
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { status, jobs in
                let label = jobs.count == 1 ? "notification" : "notifications"
                let qualifier = status == .success ? "" : "\(status) "
                return "\(jobs.count) \(qualifier)\(label)"
            }
        var summary = active + approvals + counts + notificationCounts
        if approvals.isEmpty && isWaitingForApproval { summary.insert("awaiting approval", at: 0) }
        if isPending { summary.append("waiting for workflows") }
        return summary.isEmpty ? "-" : summary.joined(separator: ", ")
    }

    // The pipeline UUID is a valid input to `workflows`, so it stays the id.
    public var idValue: String { pipeline.id }
}

extension Workflow: CircleCIRow {
    public static var tableColumns: [String] { ["NAME", "STATUS", "CREATED", "ID"] }
    public var tableValues: [String] {
        [name, status.rawValue, short(createdAt), id]
    }
    public var idValue: String { id }
}

extension Job: CircleCIRow {
    // A job is identified by its per-project integer `job_number`, which every
    // build-level command (`job`, `steps`, `logs`, `watch`, …) consumes. The
    // opaque `id` UUID is not accepted as input anywhere, so it is not shown;
    // it survives on the model only as the approval-request fallback.
    public static var tableColumns: [String] { ["NAME", "TYPE", "STATUS", "JOB_NUMBER"] }
    public var tableValues: [String] {
        [name, type.rawValue, status.rawValue, jobNumber.map(String.init) ?? "-"]
    }
    public var idValue: String { jobNumber.map(String.init) ?? "-" }
}

extension JobDetail: CircleCIRow {
    public static var tableColumns: [String] { ["NUMBER", "NAME", "STATUS", "DURATION_MS", "WEB_URL"] }
    public var tableValues: [String] {
        [String(number), nonEmpty(name), status.rawValue, duration.map(String.init) ?? "-", nonEmpty(webURL)]
    }
    public var idValue: String { String(number) }
}

extension Step: CircleCIRow {
    public static var tableColumns: [String] { ["STEP", "NAME", "STATUS", "EXIT", "TYPE"] }
    public var tableValues: [String] {
        let action = actions.first
        return [
            action?.step.map(String.init) ?? "-",
            name,
            action?.status?.rawValue ?? "-",
            action?.exitCode.map(String.init) ?? "-",
            nonEmpty(action?.type)
        ]
    }
    public var idValue: String { name }
}

extension Artifact: CircleCIRow {
    public static var tableColumns: [String] { ["PATH", "NODE"] }
    public var tableValues: [String] {
        [path, nodeIndex.map(String.init) ?? "-"]
    }
    public var idValue: String { path }
}

extension TestResult: CircleCIRow {
    public static var tableColumns: [String] { ["RESULT", "CLASSNAME", "NAME", "TIME"] }
    public var tableValues: [String] {
        [nonEmpty(result), nonEmpty(classname), nonEmpty(name), runTime.map { String(format: "%.3f", $0) } ?? "-"]
    }
    public var idValue: String { [classname, name].compactMap { $0 }.joined(separator: ".") }
}

extension Collaboration: CircleCIRow {
    public static var tableColumns: [String] { ["SLUG", "NAME", "VCS_TYPE"] }
    public var tableValues: [String] {
        [nonEmpty(slug), nonEmpty(name), nonEmpty(vcsType)]
    }
    public var idValue: String { slug ?? name ?? (id ?? "-") }
}

extension Me: CircleCIRow {
    public static var tableColumns: [String] { ["ID", "LOGIN", "NAME"] }
    public var tableValues: [String] {
        [id, nonEmpty(login), nonEmpty(name)]
    }
    public var idValue: String { id }
}

extension TriggerPipelineResponse: CircleCIRow {
    public static var tableColumns: [String] { ["NUMBER", "STATE", "CREATED", "ID"] }
    public var tableValues: [String] {
        [number.map(String.init) ?? "-", state?.rawValue ?? "-", short(createdAt), id]
    }
    public var idValue: String { id }
}
