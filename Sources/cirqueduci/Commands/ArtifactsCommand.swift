//
//  ArtifactsCommand.swift
//  cirqueduci
//

import Foundation
import ArgumentParser
import CircleCIKit

/// `cirqueduci artifacts`: a write command, so it is never under
/// `cirqueduci ro`. With `--download <dir>` it writes files to disk.
/// `cirqueduci ro artifacts` is `ReadOnlyArtifactsCommand`. Both take
/// `ArtifactsOptions` and list with its `list()`, so the listing cannot drift.
struct ArtifactsCommand: AsyncParsableCommand {
    static var configuration = CommandConfiguration(
        commandName: "artifacts",
        abstract: "List a build job's artifacts, or download them to a directory."
    )

    @OptionGroup var options: ArtifactsOptions

    @Option(name: [.short, .long], help: "Download all artifacts into this directory (preserving their paths).")
    var download: String?

    @Option(name: .long, help: "With --download, only download artifacts whose path contains this text (case-sensitive). A full path selects one artifact.")
    var match: String?

    func validate() throws {
        if match != nil && download == nil {
            throw ValidationError("--match requires --download.")
        }
    }

    func run() async throws {
        guard let download = download else {
            try await options.list()
            return
        }
        let locator = options.locator
        let directory = URL(fileURLWithPath: (download as NSString).expandingTildeInPath)
        let result = try await CircleCIClient.shared.downloadArtifacts(projectSlug: locator.project,
                                                                       jobNumber: locator.jobNumber,
                                                                       to: directory,
                                                                       match: match)
        for item in result.downloaded {
            print("\(item.byteCount)\t\(item.localURL.path)")
        }
        for item in result.skipped {
            FileHandle.standardError.write(Data("skipped \(item.path): \(item.reason)\n".utf8))
        }
        if result.downloaded.isEmpty && result.skipped.isEmpty {
            if let match = match {
                print("No artifacts matching \"\(match)\" found for job \(locator.jobNumber).")
            } else {
                print("No artifacts found for job \(locator.jobNumber).")
            }
        } else if !result.skipped.isEmpty {
            let summary = Self.skipSummary(downloaded: result.downloaded.count,
                                           skipped: result.skipped.count,
                                           match: match)
            FileHandle.standardError.write(Data((summary + "\n").utf8))
            throw ExitCode(1) // some selected artifacts were not saved
        }
    }

    /// The stderr line after a download that skipped artifacts, e.g.
    /// `3 artifact(s) matched "coverage": 1 downloaded, 2 skipped.`
    static func skipSummary(downloaded: Int, skipped: Int, match: String?) -> String {
        let selected = match.map { "matched \"\($0)\"" } ?? "found"
        return "\(downloaded + skipped) artifact(s) \(selected): \(downloaded) downloaded, \(skipped) skipped."
    }
}

/// `cirqueduci ro artifacts`: lists a job's artifacts, or writes ONE
/// artifact's bytes to stdout. Under `ro`, cirqueduci writes no file itself:
/// any file write is done by the caller's shell redirect, inside the agent's
/// sandbox and permission rules.
struct ReadOnlyArtifactsCommand: ReadOnlyCommand {
    static var configuration = CommandConfiguration(
        commandName: "artifacts",
        abstract: "List a build job's artifacts, or write one artifact's bytes to stdout.",
        discussion: "--download takes one artifact path exactly as the listing shows it. stdout must not be a terminal: redirect it to a file, for example `> app.zip`. Under `cirqueduci ro`, cirqueduci itself writes no file."
    )

    @OptionGroup var options: ArtifactsOptions

    @Option(
        name: [.short, .long],
        help: ArgumentHelp(
            "Write the bytes of the artifact at exactly this path (as the listing shows it) to stdout.",
            valueName: "artifact-path"
        )
    )
    var download: String?

    func run() async throws {
        guard let path = download else {
            try await options.list()
            return
        }
        // Before any network, so binary data never lands in a terminal.
        try Self.refuseTerminal(isatty(STDOUT_FILENO) == 1, path: path)
        let data = try await CircleCIClient.shared.artifactData(projectSlug: options.locator.project,
                                                                jobNumber: options.locator.jobNumber,
                                                                path: path)
        FileHandle.standardOutput.write(data)
    }

    /// Throws when stdout is a terminal. A plain error rather than a
    /// `ValidationError`, so ArgumentParser does not print the root usage,
    /// which names commands outside `ro`.
    static func refuseTerminal(_ stdoutIsTerminal: Bool, path: String) throws {
        if stdoutIsTerminal {
            throw CircleCIError.stdoutIsTerminal(suggestedFileName: (path as NSString).lastPathComponent)
        }
    }
}

/// The arguments of `cirqueduci artifacts` and `cirqueduci ro artifacts`, and
/// the listing they share.
struct ArtifactsOptions: ParsableArguments {
    @OptionGroup var locator: JobLocatorOptions

    @Option(name: [.short, .long], help: "Output format (listing only).")
    var format: OutputFormat = .table

    func list() async throws {
        let artifacts = try await CircleCIClient.shared.artifacts(projectSlug: locator.project,
                                                                  jobNumber: locator.jobNumber)
        try Cirqueduci.emit(artifacts, format: format)
    }
}
