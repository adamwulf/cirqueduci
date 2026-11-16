import XCTest
@testable import CircleCIKit

/// The read-only backstop in `CircleCIAPI.send` (turned on under
/// `cirqueduci ro`), and `artifactData`, the stdout download that
/// `cirqueduci ro artifacts --download` uses.
final class ReadOnlyTests: XCTestCase {

    private func makeAPI(_ stub: StubTransport, token: String? = "test-token", readOnly: Bool) -> CircleCIAPI {
        CircleCIAPI(transport: stub, token: token, readOnly: readOnly, minRetryDelay: 0, maxRetryDelay: 0)
    }

    private func assertReadOnlyViolation<T>(_ result: Result<T, CircleCIError>, method: String,
                                            file: StaticString = #filePath, line: UInt = #line) {
        guard case .failure(.readOnlyViolation(let refused, _)) = result else {
            return XCTFail("expected .readOnlyViolation, got \(result)", file: file, line: line)
        }
        XCTAssertEqual(refused, method, file: file, line: line)
    }

    // MARK: - The guard

    func testReadOnlyIsOffByDefault() async {
        let api = CircleCIAPI(transport: StubTransport(), token: "test-token")
        XCTAssertFalse(api.readOnly)

        let stub = StubTransport().on("/cancel", method: "POST", json: Fixtures.approveAccepted)
        let result = await makeAPI(stub, readOnly: false).cancelWorkflow(id: "wf-id")
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(stub.requests.map(\.method), ["POST"])
    }

    func testReadOnlyStillSendsGETs() async throws {
        let stub = StubTransport().on("/me", json: Fixtures.me)
        let result = await makeAPI(stub, readOnly: true).me()
        guard case .success(let me) = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(me.login, "adamwulf")
        XCTAssertEqual(stub.requests.map(\.method), ["GET"])
    }

    func testReadOnlyRefusesEveryWriteBeforeTheNetwork() async {
        // A stub that would answer anything, so only the guard can stop a request.
        let stub = StubTransport().on(where: { _ in true }) { _ in StubReply(json: Fixtures.approveAccepted) }
        let api = makeAPI(stub, readOnly: true)

        assertReadOnlyViolation(await api.triggerPipeline(projectSlug: "gh/museapphq/Muse",
                                                          request: TriggerPipelineRequest(branch: "main")),
                                method: "POST")
        assertReadOnlyViolation(await api.approveJob(workflowId: "wf-id", approvalRequestId: "req-id"), method: "POST")
        assertReadOnlyViolation(await api.cancelWorkflow(id: "wf-id"), method: "POST")
        assertReadOnlyViolation(await api.rerunWorkflow(id: "wf-id"), method: "POST")

        let url = URL(string: "https://circleci.com/api/v2/me")!
        for method in ["PUT", "PATCH", "DELETE", "post"] {
            assertReadOnlyViolation(await api.send(method: method, url: url), method: method)
        }
        XCTAssertTrue(stub.requests.isEmpty, "nothing may reach the transport: \(stub.requests.map(\.method))")
    }

    func testReadOnlyRefusesAWriteEvenWithoutAToken() async {
        let stub = StubTransport()
        let result = await makeAPI(stub, token: nil, readOnly: true).cancelWorkflow(id: "wf-id")
        assertReadOnlyViolation(result, method: "POST")
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testReadOnlyViolationThrowsThroughTheClient() async {
        let stub = StubTransport().on(where: { _ in true }) { _ in StubReply(json: Fixtures.approveAccepted) }
        let client = CircleCIClient(api: makeAPI(stub, readOnly: true))
        do {
            _ = try await client.rerunWorkflow(id: "wf-id")
            XCTFail("expected a read-only violation")
        } catch CircleCIError.readOnlyViolation(let method, let url) {
            XCTAssertEqual(method, "POST")
            XCTAssertEqual(url.absoluteString, "https://circleci.com/api/v2/workflow/wf-id/rerun")
        } catch {
            XCTFail("expected .readOnlyViolation, got \(error)")
        }
        XCTAssertTrue(stub.requests.isEmpty)
    }

    // MARK: - artifactData

    func testArtifactDataFetchesTheArtifactAtExactlyThatPath() async throws {
        let stub = StubTransport()
            .on("/artifacts", json: Fixtures.artifactsPage)
            .on("output.circle-artifacts.com/abc/build/app.zip", json: "ZIP-BYTES")
        let client = CircleCIClient(api: makeAPI(stub, readOnly: true))
        let data = try await client.artifactData(projectSlug: "gh/museapphq/Muse", jobNumber: 40796, path: "build/app.zip")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ZIP-BYTES")
        XCTAssertEqual(stub.requests.map(\.method), ["GET", "GET"])
        XCTAssertEqual(stub.requests.last?.url.absoluteString, "https://output.circle-artifacts.com/abc/build/app.zip")
    }

    func testArtifactDataNeedsTheExactPath() async {
        let stub = StubTransport().on("/artifacts", json: Fixtures.artifactsPage)
        let client = CircleCIClient(api: makeAPI(stub, readOnly: true))
        do {
            // A substring is not enough: under `ro`, --download names one artifact.
            _ = try await client.artifactData(projectSlug: "gh/museapphq/Muse", jobNumber: 40796, path: "app.zip")
            XCTFail("expected .artifactNotFound")
        } catch CircleCIError.artifactNotFound(let path) {
            XCTAssertEqual(path, "app.zip")
        } catch {
            XCTFail("expected .artifactNotFound, got \(error)")
        }
        XCTAssertEqual(stub.requests.count, 1, "only the listing; no download")
    }

    func testArtifactNotFoundExplainsAnExpandedTilde() {
        // Unquoted, `--download ~/build/app.zip` reaches cirqueduci as an absolute path.
        XCTAssertEqual(CircleCIError.unexpandedHomePath("/Users/me/build/app.zip", home: "/Users/me"), "~/build/app.zip")
        XCTAssertEqual(CircleCIError.unexpandedHomePath("/Users/me/build/app.zip", home: "/Users/me/"), "~/build/app.zip")
        XCTAssertNil(CircleCIError.unexpandedHomePath("~/build/app.zip", home: "/Users/me"))
        XCTAssertNil(CircleCIError.unexpandedHomePath("/Users/meme/app.zip", home: "/Users/me"))

        let expanded = CircleCIError.artifactNotFound(path: NSHomeDirectory() + "/build/app.zip").localizedDescription
        XCTAssertTrue(expanded.contains("quote the path, for example '~/build/app.zip'"), expanded)
        let plain = CircleCIError.artifactNotFound(path: "build/app.zip").localizedDescription
        XCTAssertFalse(plain.contains("quote"), plain)
    }

    func testArtifactDataRefusesAPathThatSeveralNodesShare() async {
        let twoNodes = """
        { "items": [
            { "path": "test-results/results.xml", "node_index": 0,
              "url": "https://output.circle-artifacts.com/abc/0/test-results/results.xml" },
            { "path": "test-results/results.xml", "node_index": 1,
              "url": "https://output.circle-artifacts.com/abc/1/test-results/results.xml" }
          ], "next_page_token": null }
        """
        let stub = StubTransport().on("/artifacts", json: twoNodes)
        let client = CircleCIClient(api: makeAPI(stub, readOnly: true))
        do {
            _ = try await client.artifactData(projectSlug: "gh/museapphq/Muse", jobNumber: 40796,
                                              path: "test-results/results.xml")
            XCTFail("expected .multipleArtifacts")
        } catch CircleCIError.multipleArtifacts(let path, let count) {
            XCTAssertEqual(path, "test-results/results.xml")
            XCTAssertEqual(count, 2)
        } catch {
            XCTFail("expected .multipleArtifacts, got \(error)")
        }
        XCTAssertEqual(stub.requests.count, 1, "only the listing; no download")
    }
}
