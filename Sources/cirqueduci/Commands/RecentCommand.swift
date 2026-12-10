//
//  RecentCommand.swift
//  cirqueduci
//

import Foundation
import ArgumentParser
import CircleCIKit

struct RecentCommand: ReadOnlyCommand {
    static var configuration = CommandConfiguration(
        commandName: "recent",
        abstract: "Show running, waiting, and recent pipelines by descending pipeline number."
    )

    @Option(name: [.short, .long], help: "Project slug, e.g. gh/museapphq/Muse.")
    var project: String

    // `-h` is reserved for --help, so this option is long-only.
    @Option(name: .long, help: "Hours of pipeline activity to show. Running and queued jobs have no age limit within the scan.")
    var hours: Double = 24

    @Flag(name: .long, help: "Only show running and queued jobs.")
    var running: Bool = false

    @Option(name: [.short, .long], help: "Maximum number of pipelines to scan.")
    var limit: Int = 50

    @Option(name: [.short, .long], help: "Output format.")
    var format: OutputFormat = .table

    func validate() throws {
        if !hours.isFinite || hours <= 0 {
            throw ValidationError("--hours must be a finite number greater than 0.")
        }
        if limit < 1 {
            throw ValidationError("--limit must be at least 1.")
        }
    }

    func run() async throws {
        let since = Date().addingTimeInterval(-hours * 3600)
        let activity = try await CircleCIClient.shared.recentActivity(
            projectSlug: project,
            since: since,
            maxPipelines: limit,
            onlyRunning: running
        )
        try Cirqueduci.emit(activity, format: format)
    }
}
