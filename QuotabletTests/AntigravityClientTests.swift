import Darwin
import Foundation
import XCTest

final class AntigravityClientTests: XCTestCase {
    func testDecodesModelGroupsWithWeeklyFiveHourExhaustedAndDisabledBuckets() throws {
        let payload = Data(
            #"""
            {
              "conversation_id": "",
              "status": "SUCCESS",
              "response": "synthetic text",
              "duration_seconds": 0,
              "num_turns": 0,
              "command": {
                "name": "usage",
                "data": {
                  "description": "Synthetic description",
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "description": "Synthetic group",
                      "buckets": [
                        {
                          "id": "gemini-weekly",
                          "name": "Weekly Limit Remaining",
                          "window": "weekly",
                          "remaining_fraction": 0.2,
                          "reset_time": "2027-01-17T12:00:00Z"
                        },
                        {
                          "id": "gemini-5h",
                          "name": "Five Hour Limit Remaining",
                          "window": "5h",
                          "remaining_fraction": 0.85,
                          "reset_time": "2027-01-15T17:30:00.500Z"
                        }
                      ]
                    },
                    {
                      "name": "Claude and GPT models",
                      "description": "Synthetic group",
                      "buckets": [
                        {
                          "id": "3p-weekly",
                          "name": "Weekly Limit Remaining",
                          "window": "weekly",
                          "remaining_fraction": 0,
                          "reset_time": "2027-01-16T08:00:00Z"
                        },
                        {
                          "id": "3p-5h",
                          "name": "Five Hour Limit Remaining",
                          "window": "5h",
                          "disabled": true,
                          "remaining_fraction": 1
                        }
                      ]
                    }
                  ]
                }
              }
            }
            """#.utf8
        )
        let receivedAt = Date(timeIntervalSince1970: 1_800_000_000)

        let snapshot = try AntigravityClient.decode(payload, receivedAt: receivedAt)
        let usage = try XCTUnwrap(snapshot.providerUsage(now: receivedAt).first)
        let detail = try XCTUnwrap(snapshot.providerDetail(of: "antigravity", now: receivedAt))
        let account = try XCTUnwrap(detail.accounts.first)

        XCTAssertEqual(usage.provider, "antigravity")
        XCTAssertEqual(usage.accountCount, 1)
        XCTAssertEqual(usage.measured.map(\.quota.limitID), ["gemini-weekly"])
        XCTAssertEqual(try XCTUnwrap(usage.usedFraction), 0.8, accuracy: 0.0001)
        XCTAssertEqual(usage.spokenSummary, "Antigravity 80% used, 1 account")
        // The Claude and GPT models ran out, and the Gemini ones have a limit of their own.
        XCTAssertEqual(account.status, .partlyExhausted)
        XCTAssertEqual(account.windows.map(\.name.short), ["Gemini 7d", "Gemini 5h", "Claude/GPT 7d", "Claude/GPT 5h"])
        XCTAssertEqual(account.windows.map(\.name.spoken), [
            "Gemini Models 7 day",
            "Gemini Models 5 hour",
            "Claude and GPT models 7 day",
            "Claude and GPT models 5 hour"
        ])
        XCTAssertEqual(try XCTUnwrap(account.windows[0].usedFraction), 0.8, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(account.windows[1].usedFraction), 0.15, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(account.windows[2].usedFraction), 1.0, accuracy: 0.0001)
        XCTAssertEqual(account.windows[2].urgency, .exhausted)
        XCTAssertNil(account.windows[3].usedFraction)
        XCTAssertNil(account.windows[3].urgency)
        XCTAssertNil(account.windows[3].resetsAt)
        XCTAssertNotNil(account.windows[0].resetsAt)
        XCTAssertNotNil(account.windows[1].resetsAt)
    }

    func testUnauthenticatedStderrProducesDisconnectedAccountWithoutLeakingRawStderr() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletAgyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = try makeExecutable(
            in: directory,
            body: """
            #!/bin/sh
            [ "$1" = "usage" ] && [ "$2" = "--json" ] || exit 64
            printf '%s\\n' 'Error: Please sign in to view account usage. synthetic-secret-token' >&2
            exit 1
            """
        )

        let snapshot = try await AntigravityClient().fetch(
            configuration: CLIConfiguration(executablePath: executable.path, homeDirectory: directory)
        )
        let detail = try XCTUnwrap(snapshot.providerDetail(of: "antigravity", now: Date()))

        XCTAssertTrue(snapshot.reports.isEmpty)
        XCTAssertEqual(detail.problems.count, 1)
        XCTAssertEqual(detail.problems[0].problem.kind, .disconnected)
        XCTAssertEqual(detail.problems[0].problem.reason, "Sign in required")
        XCTAssertEqual(detail.problems[0].lines(now: Date()), ["Sign in required"])
        XCTAssertFalse((detail.problems[0].problem.reason ?? "").contains("synthetic-secret-token"))
    }

    func testCommandFailureNeverReturnsRawStderr() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletAgyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = try makeExecutable(
            in: directory,
            body: """
            #!/bin/sh
            printf '%s\\n' 'synthetic-private-agy-diagnostic' >&2
            exit 23
            """
        )

        do {
            _ = try await AntigravityClient().fetch(
                configuration: CLIConfiguration(executablePath: executable.path, homeDirectory: directory)
            )
            XCTFail("A nonzero command must not produce a usage snapshot.")
        } catch let error as AntigravityClientError {
            XCTAssertEqual(error, .commandFailed(23))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-private-agy-diagnostic"))
        }
    }

    func testBrokenExplicitPathDoesNotFallBackToAutomaticDiscovery() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletAgyTests-\(UUID().uuidString)", isDirectory: true)
        do {
            _ = try await AntigravityClient().fetch(
                configuration: CLIConfiguration(executablePath: directory.appendingPathComponent("missing-agy").path)
            )
            XCTFail("A configured but missing executable must not use automatic discovery.")
        } catch let error as AntigravityClientError {
            XCTAssertEqual(error, .configuredExecutableUnavailable)
        } catch {
            XCTFail("The executable boundary must return a safe Antigravity error.")
        }
    }

    func testMalformedAndEmptyResponsesAreHandledSafely() throws {
        for invalid in [
            "{}",
            #"{"status":"ERROR","command":{"name":"usage","data":{"groups":[]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"models","data":{"groups":[]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{}}}"#
        ] {
            XCTAssertThrowsError(try AntigravityClient.decode(Data(invalid.utf8))) { error in
                XCTAssertEqual(error as? AntigravityClientError, .invalidResponse)
            }
        }

        let empty = Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#.utf8)
        let snapshot = try AntigravityClient.decode(empty)
        XCTAssertTrue(snapshot.isEmpty)
    }

    private func makeExecutable(in directory: URL, body: String) throws -> URL {
        let executable = directory.appendingPathComponent("synthetic-agy")
        try body.write(to: executable, atomically: true, encoding: .utf8)
        guard Darwin.chmod(executable.path, mode_t(S_IRUSR | S_IWUSR | S_IXUSR)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return executable
    }
}
