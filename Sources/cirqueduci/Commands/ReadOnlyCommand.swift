//
//  ReadOnlyCommand.swift
//  cirqueduci
//
//  `cirqueduci ro <command>`: the read-only commands, and nothing else.
//

import Foundation
import ArgumentParser

/// A command that changes nothing on CircleCI (it only sends GET requests, so
/// it never triggers, approves, cancels, or reruns anything) and writes no
/// local file. Only these commands can be listed under `cirqueduci ro`.
protocol ReadOnlyCommand: AsyncParsableCommand {}

/// `cirqueduci ro <command>`: the read-only commands, and nothing else.
///
/// `cirqueduci ro pipelines` is the same command as `cirqueduci pipelines`.
/// The group exists so that an agent can be allowed to run only
/// `cirqueduci ro ...`. It can then read pipelines, logs, and artifacts, and
/// watch a job, but it cannot start or change CI work, because the write
/// commands are not in this group.
///
/// Under `ro`, `Cirqueduci.main` also puts `CircleCIAPI` in read-only mode, so
/// any request other than a GET is refused before it reaches the network.
struct ReadOnly: AsyncParsableCommand {

    /// The read-only commands that are the same at the top level and under
    /// `ro`. The array type makes the compiler reject a command that does not
    /// conform to `ReadOnlyCommand`.
    static let sharedCommands: [any ReadOnlyCommand.Type] = [
        MeCommand.self,
        ProjectsCommand.self,
        PipelinesCommand.self,
        RecentCommand.self,
        WorkflowsCommand.self,
        JobsCommand.self,
        JobCommand.self,
        StepsCommand.self,
        LogsCommand.self,
        TestsCommand.self,
        WatchCommand.self
    ]

    /// Everything under `ro`: the shared commands, then the read-only form of
    /// each write command whose file-writing option can be dropped
    /// (`artifacts`, whose `--download` writes one artifact to stdout instead
    /// of files to a directory).
    static let commands: [any ReadOnlyCommand.Type] = sharedCommands + [ReadOnlyArtifactsCommand.self]

    static var configuration = CommandConfiguration(
        commandName: "ro",
        abstract: "Run a read-only command. Commands that start or change CI work (trigger, approve, cancel, rerun) are not available here.",
        subcommands: commands.map { $0 as any ParsableCommand.Type }
    )

    /// Whether this process was started as `cirqueduci ro ...`. `arguments` is
    /// the full argv, program name first.
    ///
    /// The root command takes no options of its own, so `ro` can only appear
    /// as the first argument. A later `ro` (for example `--branch ro`) is an
    /// option value, not this group.
    static func isInvoked(by arguments: [String]) -> Bool {
        arguments.dropFirst().first == configuration.commandName
    }
}
