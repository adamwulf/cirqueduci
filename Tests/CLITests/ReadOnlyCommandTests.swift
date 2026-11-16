import XCTest
import ArgumentParser
@testable import cirqueduci
@testable import CircleCIKit

/// `cirqueduci ro` must hold only the read-only commands, so an agent allowed
/// to run only `cirqueduci ro ...` cannot start or change CI work, and
/// cirqueduci writes no file under it. Parsing only — no network.
final class ReadOnlyCommandTests: XCTestCase {

    private func names(_ commands: [any ParsableCommand.Type]) -> [String] {
        commands.map { $0._commandName }
    }

    private var roCommands: [any ParsableCommand.Type] {
        ReadOnly.configuration.subcommands
    }

    // MARK: - what is under ro

    func testRoHasExactlyTheReadOnlyCommands() {
        // Adding a command to `ro` is a decision: update this list on purpose.
        XCTAssertEqual(names(roCommands), ["me", "projects", "pipelines", "recent", "workflows", "jobs", "job",
                                           "steps", "logs", "tests", "watch", "artifacts"])
        for command in roCommands {
            XCTAssertTrue(command is any ReadOnlyCommand.Type, "\(command) is under `cirqueduci ro` but is not a ReadOnlyCommand")
            XCTAssertTrue(command.configuration.subcommands.isEmpty, "\(command) is a group; its children need checking too")
        }
    }

    func testEveryTopLevelReadOnlyCommandIsUnderRoAsTheSameType() {
        let topLevelReadOnly = Cirqueduci.configuration.subcommands.filter { $0 is any ReadOnlyCommand.Type }
        XCTAssertEqual(topLevelReadOnly.count, ReadOnly.sharedCommands.count)
        for command in topLevelReadOnly {
            let twin = roCommands.first { $0._commandName == command._commandName }
            XCTAssertNotNil(twin, "\(command) is read-only but is not under `cirqueduci ro`")
            if let twin = twin {
                XCTAssertEqual(ObjectIdentifier(twin), ObjectIdentifier(command), "`ro \(command._commandName)` is a different type")
            }
        }
    }

    func testTheRestOfRoIsTheReadOnlyFormOfAWriteCommand() {
        // Under `ro`, only `artifacts` differs from its top-level form: there,
        // --download writes files to a directory.
        let shared = Set(ReadOnly.sharedCommands.map { ObjectIdentifier($0) })
        let readOnlyForms = roCommands.filter { !shared.contains(ObjectIdentifier($0)) }
        XCTAssertEqual(names(readOnlyForms), ["artifacts"])
        for form in readOnlyForms {
            let full = Cirqueduci.configuration.subcommands.first { $0._commandName == form._commandName }
            XCTAssertNotNil(full, "\(form) has no full form under `cirqueduci`")
            XCTAssertFalse(full is any ReadOnlyCommand.Type, "the full form of \(form) writes files, so it is not read-only")
        }
    }

    func testRoIsTheLastRootSubcommand() {
        // A static lookup by type (helpMessage(for:)) finds a shared command at
        // its first parent, which must be the top level.
        XCTAssertEqual(Cirqueduci.configuration.subcommands.last?._commandName, "ro")
    }

    /// The whole option surface of each `ro` command. An option added later to
    /// one of these commands changes its line here, which forces a decision on
    /// whether `ro` may have it (for example, one that writes a file).
    /// Shared commands show their top-level path, because `ro` is last.
    func testTheUsageOfEachRoCommandIsPinned() {
        func usage(_ command: any ParsableCommand.Type) -> String? {
            Cirqueduci.helpMessage(for: command, columns: 1000)
                .split(separator: "\n")
                .first { $0.hasPrefix("USAGE: ") }
                .map(String.init)
        }
        let expected: [String: String] = [
            "me": "USAGE: cirqueduci me [--orgs] [--format <format>]",
            "projects": "USAGE: cirqueduci projects [<slug>] [--format <format>]",
            "pipelines": "USAGE: cirqueduci pipelines [<pipeline-id>] [--project <project>] [--org <org>] [--mine] [--branch <branch>] [--limit <limit>] [--format <format>]",
            "recent": "USAGE: cirqueduci recent --project <project> [--hours <hours>] [--running] [--limit <limit>] [--format <format>]",
            "workflows": "USAGE: cirqueduci workflows [<pipeline-id>] [--id <id>] [--limit <limit>] [--format <format>]",
            "jobs": "USAGE: cirqueduci jobs <workflow-id> [--approvable] [--limit <limit>] [--format <format>]",
            "job": "USAGE: cirqueduci job <job-number> --project <project> [--format <format>]",
            "steps": "USAGE: cirqueduci steps <job-number> --project <project> [--format <format>]",
            "logs": "USAGE: cirqueduci logs <job-number> --project <project> [--step <step>] [--raw]",
            "tests": "USAGE: cirqueduci tests <job-number> --project <project> [--format <format>]",
            "watch": "USAGE: cirqueduci watch <job-number> --project <project> [--interval <interval>] [--timeout <timeout>] [--format <format>]",
            "artifacts": "USAGE: cirqueduci ro artifacts <job-number> --project <project> [--format <format>] [--download <artifact-path>]"
        ]
        XCTAssertEqual(Set(expected.keys), Set(names(roCommands)))
        for command in roCommands {
            XCTAssertEqual(usage(command), expected[command._commandName], "usage of `ro \(command._commandName)` changed")
        }
    }

    // MARK: - write commands

    func testWriteCommandsAreOnlyAtTheTop() {
        for command in [TriggerCommand.self, ApproveCommand.self, CancelCommand.self, RerunCommand.self,
                        ArtifactsCommand.self] as [any ParsableCommand.Type] {
            XCTAssertTrue(Cirqueduci.configuration.subcommands.contains { ObjectIdentifier($0) == ObjectIdentifier(command) },
                          "\(command) is not under `cirqueduci`")
            XCTAssertFalse(roCommands.contains { ObjectIdentifier($0) == ObjectIdentifier(command) },
                           "\(command) is under `cirqueduci ro`")
            XCTAssertFalse(command is any ReadOnlyCommand.Type, "\(command) changes CI or writes files but is a ReadOnlyCommand")
        }
    }

    func testRoRejectsTheWriteCommands() throws {
        let writes: [[String]] = [
            ["trigger", "--project", "gh/museapphq/Muse", "--branch", "main"],
            ["approve", "d6e3cf7a", "--job", "approve-mac-release"],
            ["cancel", "d6e3cf7a"],
            ["rerun", "d6e3cf7a"]
        ]
        for arguments in writes {
            XCTAssertNoThrow(try Cirqueduci.parseAsRoot(arguments), "\(arguments) should parse at the top")
            XCTAssertThrowsError(try Cirqueduci.parseAsRoot(["ro"] + arguments), "\(arguments) parsed under `ro`")
        }
    }

    // MARK: - shared commands parse the same

    func testRoPipelinesParsesTheSameAsPipelines() throws {
        let arguments = ["pipelines", "--project", "gh/museapphq/Muse", "--branch", "main", "--limit", "5", "--format", "json"]
        let plain = try XCTUnwrap(try Cirqueduci.parseAsRoot(arguments) as? PipelinesCommand)
        let readOnly = try XCTUnwrap(try Cirqueduci.parseAsRoot(["ro"] + arguments) as? PipelinesCommand)
        for command in [plain, readOnly] {
            XCTAssertEqual(command.project, "gh/museapphq/Muse")
            XCTAssertEqual(command.branch, "main")
            XCTAssertEqual(command.limit, 5)
            XCTAssertEqual(command.format, .json)
        }
    }

    func testRoWatchParsesTheSameAsWatch() throws {
        let arguments = ["watch", "89693", "--project", "gh/museapphq/Muse", "--interval", "30", "--timeout", "3600"]
        let plain = try XCTUnwrap(try Cirqueduci.parseAsRoot(arguments) as? WatchCommand)
        let readOnly = try XCTUnwrap(try Cirqueduci.parseAsRoot(["ro"] + arguments) as? WatchCommand)
        for command in [plain, readOnly] {
            XCTAssertEqual(command.locator.jobNumber, 89693)
            XCTAssertEqual(command.locator.project, "gh/museapphq/Muse")
            XCTAssertEqual(command.interval, 30)
            XCTAssertEqual(command.timeout, 3600)
        }
    }

    // MARK: - artifacts: two forms

    func testRoArtifactsListsTheSameAsArtifacts() throws {
        let arguments = ["artifacts", "40796", "-p", "gh/museapphq/Muse", "--format", "jsonl"]
        let plain = try XCTUnwrap(try Cirqueduci.parseAsRoot(arguments) as? ArtifactsCommand)
        let readOnly = try XCTUnwrap(try Cirqueduci.parseAsRoot(["ro"] + arguments) as? ReadOnlyArtifactsCommand)
        for options in [plain.options, readOnly.options] {
            XCTAssertEqual(options.locator.jobNumber, 40796)
            XCTAssertEqual(options.locator.project, "gh/museapphq/Muse")
            XCTAssertEqual(options.format, .jsonl)
        }
        XCTAssertNil(plain.download)
        XCTAssertNil(readOnly.download)
    }

    func testRoArtifactsDownloadTakesOneArtifactPath() throws {
        let command = try XCTUnwrap(try Cirqueduci.parseAsRoot(["ro", "artifacts", "40796", "-p", "gh/museapphq/Muse",
                                                                "--download", "build/app.zip"]) as? ReadOnlyArtifactsCommand)
        XCTAssertEqual(command.download, "build/app.zip")
        XCTAssertEqual(try XCTUnwrap(try Cirqueduci.parseAsRoot(["ro", "artifacts", "40796", "-p", "x",
                                                                 "-d", "build/app.zip"]) as? ReadOnlyArtifactsCommand).download,
                       "build/app.zip")
    }

    func testRoArtifactsHasNoMatch() throws {
        // --match filters which artifacts are written to a directory; under
        // `ro`, --download names exactly one artifact instead.
        let arguments = ["artifacts", "40796", "-p", "gh/museapphq/Muse", "--download", "out", "--match", "app.zip"]
        XCTAssertTrue(try Cirqueduci.parseAsRoot(arguments) is ArtifactsCommand)
        XCTAssertThrowsError(try Cirqueduci.parseAsRoot(["ro"] + arguments))
    }

    func testRoArtifactsDownloadRefusesATerminal() throws {
        XCTAssertNoThrow(try ReadOnlyArtifactsCommand.refuseTerminal(false, path: "~/build/app.zip"))
        XCTAssertThrowsError(try ReadOnlyArtifactsCommand.refuseTerminal(true, path: "~/build/app.zip")) { error in
            guard case CircleCIError.stdoutIsTerminal(let name) = error else {
                return XCTFail("expected .stdoutIsTerminal, got \(error)")
            }
            XCTAssertEqual(name, "app.zip")
            // Not a ValidationError, so ArgumentParser prints no root usage.
            XCTAssertFalse(error is ValidationError)
        }
    }

    // MARK: - watch hint

    func testWatchHintNamesTheFormThatCanRun() {
        XCTAssertEqual(WatchCommand.downloadHint(jobNumber: 97336, project: "gh/museapphq/Muse", readOnly: false),
                       "download them with: cirqueduci artifacts 97336 --project gh/museapphq/Muse --download <dir>")
        XCTAssertEqual(WatchCommand.downloadHint(jobNumber: 97336, project: "gh/museapphq/Muse", readOnly: true),
                       "download one with: cirqueduci ro artifacts 97336 --project gh/museapphq/Muse --download '<artifact-path>' > <file>")
    }

    // MARK: - isInvoked

    func testIsInvokedOnlyWhenRoIsTheFirstArgument() {
        XCTAssertTrue(ReadOnly.isInvoked(by: ["cirqueduci", "ro"]))
        XCTAssertTrue(ReadOnly.isInvoked(by: ["cirqueduci", "ro", "pipelines", "--project", "gh/museapphq/Muse"]))
        XCTAssertFalse(ReadOnly.isInvoked(by: ["cirqueduci"]))
        XCTAssertFalse(ReadOnly.isInvoked(by: []))
        XCTAssertFalse(ReadOnly.isInvoked(by: ["ro"]), "the first element is the program name")
        XCTAssertFalse(ReadOnly.isInvoked(by: ["cirqueduci", "pipelines", "--project", "p", "--branch", "ro"]))
        XCTAssertFalse(ReadOnly.isInvoked(by: ["cirqueduci", "trigger", "--project", "p", "--branch", "ro"]))
    }

    func testRoCannotBeReachedAfterADoubleDash() {
        // isInvoked looks only at the first argument. That is enough because
        // the root takes no options and rejects a leading `--`.
        XCTAssertThrowsError(try Cirqueduci.parseAsRoot(["--", "ro", "me"]))
    }
}
