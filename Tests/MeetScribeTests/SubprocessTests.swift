import XCTest
@testable import MeetScribe

final class SubprocessTests: XCTestCase {
    func testCapturesStdout() throws {
        let out = try Subprocess.run("/bin/echo", ["hello"])
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
    }

    func testNonZeroExitThrowsWithStderr() {
        XCTAssertThrowsError(try Subprocess.run("/bin/sh", ["-c", "echo boom >&2; exit 3"])) { error in
            guard case SubprocessError.nonZeroExit(let code, let stderr) = error else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertEqual(code, 3)
            XCTAssertTrue(stderr.contains("boom"))
        }
    }

    func testLargeStderrDoesNotDeadlock() throws {
        // >64KB on stderr while stdout stays open used to deadlock the
        // sequential read; both pipes must drain concurrently.
        let out = try Subprocess.run("/bin/sh",
            ["-c", "yes error-line | head -c 200000 >&2; echo done"], timeout: 30)
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "done")
    }

    func testTimeoutTerminatesChild() {
        let started = Date()
        XCTAssertThrowsError(try Subprocess.run("/bin/sleep", ["60"], timeout: 1)) { error in
            guard case SubprocessError.timeout = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
    }

    func testStdinToEarlyExitingChildDoesNotCrash() throws {
        // Child exits without reading stdin; the EPIPE write must not kill us.
        let big = String(repeating: "x", count: 1_000_000)
        _ = try? Subprocess.run("/usr/bin/true", [], stdin: big, timeout: 30)
    }

    func testTimeoutCoversAChildThatNeverReadsStdin() {
        let big = String(repeating: "x", count: 1_000_000)
        let started = Date()
        XCTAssertThrowsError(
            try Subprocess.run("/bin/sleep", ["20"], stdin: big, timeout: 0.5)
        ) { error in
            guard case SubprocessError.timeout = error else {
                return XCTFail("wrong error: \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testStdinIsDelivered() throws {
        let out = try Subprocess.run("/bin/cat", [], stdin: "piped input")
        XCTAssertEqual(out, "piped input")
    }

    func testParentExitDoesNotWaitForDescendantHoldingPipe() throws {
        let started = Date()
        let out = try Subprocess.run(
            "/bin/sh",
            ["-c", "(sleep 5) & echo done"],
            timeout: 10)

        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "done")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testTimeoutTerminatesDescendants() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-process-tree-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pidFile = root.appendingPathComponent("child.pid")

        XCTAssertThrowsError(try Subprocess.run(
            "/bin/sh",
            ["-c", "sleep 60 & child=$!; echo $child > \(pidFile.path); wait"],
            timeout: 0.2))
        let child = try XCTUnwrap(
            Int32(
                String(contentsOf: pidFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)))

        XCTAssertEqual(kill(child, 0), -1)
    }

    func testDestinationEnvironmentDoesNotExposeUnrelatedSecrets() {
        setenv("AWS_SECRET_ACCESS_KEY", "must-not-leak", 1)
        defer { unsetenv("AWS_SECRET_ACCESS_KEY") }

        XCTAssertNil(Subprocess.destinationEnvironment["AWS_SECRET_ACCESS_KEY"])
    }
}

final class SubprocessErrorDescriptionTests: XCTestCase {
    func testKeepsTheFailureAfterLongStartupLogs() {
        let banner = (1...20)
            .map { "[INFO] kas.server.starting step \($0) with a fairly long startup line" }
            .joined(separator: "\n")
        let stderr = banner + "\n[ERROR] Authentication expired: run kiro-cli login\n"

        let description = SubprocessError.nonZeroExit(1, stderr: stderr).errorDescription ?? ""

        XCTAssertTrue(description.hasPrefix("exit 1: "))
        XCTAssertTrue(description.contains("Authentication expired: run kiro-cli login"))
        XCTAssertFalse(description.contains("[INFO]"))
        XCTAssertLessThanOrEqual(description.count, 520)
    }

    func testFallsBackToTheTailWhenEveryLineIsInformational() {
        let stderr = "[INFO] first\n[INFO] last line before exit"

        let description = SubprocessError.nonZeroExit(2, stderr: stderr).errorDescription ?? ""

        XCTAssertTrue(description.contains("last line before exit"))
    }
}
