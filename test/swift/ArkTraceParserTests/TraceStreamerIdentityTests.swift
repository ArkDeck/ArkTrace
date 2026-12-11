import ArkTraceCore
import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest

@testable import ArkTraceParser

final class TraceStreamerIdentityTests: XCTestCase {
    private final class CancellationBarrier: @unchecked Sendable {
        private let reached = DispatchSemaphore(value: 0)
        private let release = DispatchSemaphore(value: 0)

        func pauseUntilReleased() {
            reached.signal()
            release.wait()
        }

        private func waitBlocking() {
            reached.wait()
        }

        func waitUntilReached() async {
            await Task.detached { self.waitBlocking() }.value
        }

        func resume() {
            release.signal()
        }
    }

    private enum ParseOutcome: Sendable, Equatable {
        case success
        case cancelled
        case cleanupFailed
        case invalidArgument
        case unexpected
    }

    private enum InjectedFailure: Error {
        case cleanup
    }

    private static var repoRoot: URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()  // TraceStreamerIdentityTests.swift
            .deletingLastPathComponent()  // ArkTraceParserTests
            .deletingLastPathComponent()  // swift
            .deletingLastPathComponent()  // test
    }

    private static var binaryURL: URL {
        repoRoot.appending(path: "third_party/trace-streamer/macx/trace_streamer")
    }

    private static var manifestURL: URL {
        repoRoot.appending(path: "third_party/trace-streamer/macx/manifest.json")
    }

    private static var fixtureURL: URL {
        repoRoot.appending(path: "test/fixtures/traces/hiprofiler_data_ability.htrace")
    }

    private func requirePinnedFiles() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.binaryURL.path) else {
            throw XCTSkip("pinned trace_streamer binary is unavailable")
        }
        guard FileManager.default.isReadableFile(atPath: Self.manifestURL.path) else {
            throw XCTSkip("pinned TraceStreamer manifest is unavailable")
        }
    }

    private func makeWorkingCopy() throws -> (directory: URL, binary: URL, manifest: URL) {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-identity-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let binary = directory.appending(path: "trace_streamer")
        let manifest = directory.appending(path: "manifest.json")
        try FileManager.default.copyItem(at: Self.binaryURL, to: binary)
        try FileManager.default.copyItem(at: Self.manifestURL, to: manifest)
        return (directory, binary, manifest)
    }

    func testSignedBundleModeVerifiesReviewedNestedHelperWithoutRelocatingIt() async throws {
        try requirePinnedFiles()
        let bundle = FileManager.default.temporaryDirectory
            .appending(path: "ArkDeck-\(UUID().uuidString).app", directoryHint: .isDirectory)
        let executable = bundle.appending(path: "Contents/Helpers/trace_streamer")
        let manifest = bundle.appending(
            path: "Contents/Resources/TraceStreamer/manifest.json"
        )
        defer { try? FileManager.default.removeItem(at: bundle) }
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: manifest.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: Self.binaryURL, to: executable)
        try FileManager.default.copyItem(at: Self.manifestURL, to: manifest)

        let parser = try TraceStreamerProcessParser(
            executableURL: executable,
            manifestURL: manifest,
            executionMode: .signedBundleInPlace
        )
        let identity = try await parser.cacheIdentity()
        XCTAssertEqual(
            identity.binarySHA256,
            try TraceStreamerManifest.load(from: Self.manifestURL).binarySHA256
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: executable.path))

        let formerLocation = bundle.appending(path: "Contents/MacOS/trace_streamer")
        try FileManager.default.createDirectory(
            at: formerLocation.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: executable, to: formerLocation)
        let formerParser = try TraceStreamerProcessParser(
            executableURL: formerLocation, manifestURL: manifest,
            executionMode: .signedBundleInPlace)
        do {
            _ = try await formerParser.cacheIdentity()
            XCTFail("the current signed layout must not admit another nested location")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.details["reason"], "invalidSignedBundleLayout")
        }
    }

    func testSignedBundleModeRejectsUnreviewedLayout() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        let parser = try TraceStreamerProcessParser(
            executableURL: copy.binary,
            manifestURL: copy.manifest,
            executionMode: .signedBundleInPlace
        )

        do {
            _ = try await parser.cacheIdentity()
            XCTFail("expected signed bundle layout rejection")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .traceStreamerUnavailable)
            XCTAssertEqual(error.details["reason"], "invalidSignedBundleLayout")
        }
    }

    private func updateManifest(
        at url: URL,
        _ update: (inout [String: Any]) -> Void
    ) throws {
        let data = try Data(contentsOf: url)
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        update(&object)
        let updated = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        try updated.write(to: url, options: .atomic)
    }

    private func assertIdentityMismatch(
        _ operation: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("expected identity mismatch", file: file, line: line)
        } catch let error as ArkTraceError {
            XCTAssertEqual(
                error.code, .traceStreamerIdentityMismatch, file: file, line: line)
            XCTAssertEqual(error.stage, .preparing, file: file, line: line)
        } catch {
            XCTFail("unexpected error: \(type(of: error))", file: file, line: line)
        }
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).lowercaseHexString()
    }

    private func makeExecutableScript(_ body: String) throws -> (directory: URL, script: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-child-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let script = directory.appending(path: "fixture.zsh")
        try Data(("#!/bin/zsh\n" + body).utf8).write(to: script, options: .withoutOverwriting)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: script.path
        )
        return (directory, script)
    }

    /// A fixture body that publishes its PID and then spins until signalled.
    ///
    /// The spin is deliberate: the cancellation tests below measure how fast
    /// the child reacts to SIGTERM, and a `sleep`-based loop defers zsh's trap
    /// until the current `sleep` returns, which spends a measurable slice of
    /// the grace period the tests assert against. The deadline is the second
    /// line of defence behind `reapChildProcessGroup`: a child orphaned by a
    /// crashed or externally killed test run stops burning a core on its own
    /// instead of surviving indefinitely. It is far longer than any caller
    /// needs -- `waitForPID` gives up after ten seconds and cancellation
    /// follows immediately -- so it can never end a child while a test is
    /// still using it.
    private func boundedSpinBody(termTrap: String, lifetimeSeconds: Int = 60) -> String {
        """
        \(termTrap)
        print -r -- $$ > "$1"
        integer deadline=$(( SECONDS + \(lifetimeSeconds) ))
        while (( SECONDS < deadline )); do :; done
        """
    }

    /// Terminates a fixture child that nothing else reaped.
    ///
    /// Deleting the fixture directory does not stop a running child, so a test
    /// that unwinds before the parser terminates it -- a `waitForPID` that
    /// times out, a throwing `task.value`, a failed assertion -- would
    /// otherwise leave the script reparented to launchd, spinning forever.
    /// `Process` starts every child in its own process group, so the negative
    /// PID reaches the script and anything it spawned while leaving the test
    /// runner's own group untouched; the liveness probe keeps the signal off a
    /// PID the system has already recycled.
    private func reapChildProcessGroup(publishedAt pidFile: URL) {
        guard let data = try? Data(contentsOf: pidFile),
            let text = String(data: data, encoding: .utf8),
            let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            pid > 0,
            Darwin.kill(pid, 0) == 0
        else { return }
        _ = Darwin.kill(-pid, SIGKILL)
        _ = Darwin.kill(pid, SIGKILL)
    }

    /// A child that never publishes its PID is exactly the regression the
    /// reaping tests exist to catch, so this fails rather than skipping --
    /// a skip here is also invisible to CI, whose audit already tolerates
    /// skips from this target.
    private struct ChildDidNotStart: Error, CustomStringConvertible {
        var description: String {
            "child process never published its PID; it failed to launch"
        }
    }

    private func waitForPID(at url: URL) async throws -> pid_t {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: url),
                let text = String(data: data, encoding: .utf8),
                let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return pid
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw ChildDidNotStart()
    }

    func testBoundedPipeSinkDrainsTrailingVersionBytesThroughEOF() throws {
        for iteration in 0..<100 {
            let sink = TraceStreamerProcessParser.BoundedPipeSink(capacity: 4_096)
            let payload =
                Data(repeating: 0x78, count: 3_000)
                + Data("\ntrace_streamer version 4.3.7\n".utf8)
            try sink.pipe.fileHandleForWriting.write(contentsOf: payload)
            try sink.pipe.fileHandleForWriting.close()

            XCTAssertEqual(
                sink.finishAndDrainToEOF().data,
                payload,
                "version tail was truncated on iteration \(iteration)"
            )
        }
    }

    func testSynchronousDrainDeliversEveryByteToObserverBeyondDiagnosticCapacity() throws {
        let observed = Mutex(Data())
        let sink = TraceStreamerProcessParser.BoundedPipeSink(capacity: 4) { chunk in
            observed.withLock { $0.append(chunk) }
        }
        // Disable the live reader before writing, so this cannot accidentally
        // pass by having the readability handler consume the entire payload.
        sink.finish()
        let payload = Data("LoadingFile:1.00 MB\n".utf8)
        try sink.pipe.fileHandleForWriting.write(contentsOf: payload)
        try sink.pipe.fileHandleForWriting.close()
        let result = sink.finishAndDrainToEOF()
        XCTAssertEqual(observed.withLock { $0 }, payload)
        XCTAssertEqual(result.data, payload.prefix(4))
        XCTAssertEqual(result.observedByteCount, payload.count)
        XCTAssertTrue(result.truncated)
    }

    func testDrainWaitsForInFlightObserverBeforeDeliveringTail() async throws {
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let observed = Mutex(Data())
        let sink = TraceStreamerProcessParser.BoundedPipeSink { chunk in
            if chunk == Data("first".utf8) {
                firstEntered.signal()
                XCTAssertEqual(releaseFirst.wait(timeout: .now() + 5), .success)
            }
            observed.withLock { $0.append(chunk) }
        }
        defer { releaseFirst.signal() }
        try sink.pipe.fileHandleForWriting.write(contentsOf: Data("first".utf8))
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 5), .success)
        sink.finish()
        try sink.pipe.fileHandleForWriting.write(contentsOf: Data("tail".utf8))
        try sink.pipe.fileHandleForWriting.close()

        let started = expectation(description: "drain started")
        let premature = expectation(description: "drain must wait for the observer")
        premature.isInverted = true
        let released = Mutex(false)
        let drain = Task.detached {
            started.fulfill()
            let result = sink.finishAndDrainToEOF()
            if !released.withLock({ $0 }) { premature.fulfill() }
            return result
        }
        await fulfillment(of: [started], timeout: 5)
        await fulfillment(of: [premature], timeout: 0.1)
        released.withLock { $0 = true }
        releaseFirst.signal()
        let result = await drain.value
        XCTAssertEqual(result.data, Data("firsttail".utf8))
        XCTAssertEqual(observed.withLock { $0 }, result.data)
    }

    func testChildInvocationUsesLiteralArgumentsAndFixedNoMetaFlag() async throws {
        let fixture = try makeExecutableScript(
            """
            for argument in "$@"; do
                print -r -- "$argument"
            done
            """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sentinel = fixture.directory.appending(path: "shell-expanded")
        let source = fixture.directory.appending(path: "source; touch \(sentinel.path)")
        let output = fixture.directory.appending(path: "output.sqlite")
        let arguments = TraceStreamerProcessParser.invocationArguments(
            source: source,
            output: output
        )

        let outcome = try await TraceStreamerProcessParser.run(
            executable: fixture.script,
            arguments: arguments
        )
        let captured = String(decoding: outcome.stdout.data, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)

        XCTAssertEqual(outcome.exitStatus, 0)
        XCTAssertEqual(captured, arguments)
        XCTAssertEqual(arguments, [source.path, "-e", output.path, "-nm"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
    }

    func testChildEnvironmentRejectsAmbientPathAndDYLDForIdentityAndRealParse() async throws {
        try requirePinnedFiles()
        let ambientDirectory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-ambient-\(UUID().uuidString)", directoryHint: .isDirectory)

        let keysAndValues = [
            "PATH": ambientDirectory.path,
            "DYLD_INSERT_LIBRARIES": "/tmp/arktrace-missing-injected-library.dylib",
            "DYLD_PRINT_ENV": "1",
            "ARKTRACE_PARENT_SECRET": "must-not-reach-child",
        ]
        let previous = Dictionary(
            uniqueKeysWithValues: keysAndValues.keys.map {
                ($0, ProcessInfo.processInfo.environment[$0])
            })
        for (key, value) in keysAndValues { setenv(key, value, 1) }
        defer {
            for (key, value) in previous {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }

        let direct = try await TraceStreamerProcessParser.run(
            executable: URL(filePath: "/usr/bin/env"),
            arguments: []
        )
        let childEnvironment = Dictionary(
            uniqueKeysWithValues:
                String(decoding: direct.stdout.data, as: UTF8.self)
                .split(separator: "\n")
                .compactMap { line -> (String, String)? in
                    let fields = line.split(separator: "=", maxSplits: 1).map(String.init)
                    guard fields.count == 2 else { return nil }
                    return (fields[0], fields[1])
                }
        )
        XCTAssertEqual(childEnvironment["PATH"], "/usr/bin:/bin")
        XCTAssertNil(childEnvironment["DYLD_INSERT_LIBRARIES"])
        XCTAssertNil(childEnvironment["DYLD_PRINT_ENV"])
        XCTAssertNil(childEnvironment["ARKTRACE_PARENT_SECRET"])
        XCTAssertEqual(
            Set(childEnvironment.keys),
            Set(["LANG", "LC_ALL", "PATH", "TMPDIR"])
        )
        XCTAssertFalse(String(decoding: direct.stderr.data, as: UTF8.self).contains("DYLD"))

        let directory = FileManager.default.temporaryDirectory.appending(
            path: "arktrace-environment-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)
        let identity = try await parser.identity()
        XCTAssertEqual(identity.reportedVersion, "4.3.7")
        let parsed = try await Self.parse(
            parser: parser,
            source: Self.fixtureURL,
            destination: directory.appending(path: "trace.sqlite")
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: parsed.databaseURL.path))
    }

    func testChildDiagnosticsRemainBoundedUnderLargeOutput() async throws {
        let fixture = try makeExecutableScript(
            """
            head -c 1048576 /dev/zero
            head -c 1048576 /dev/zero >&2
            """)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let outcome = try await TraceStreamerProcessParser.run(
            executable: fixture.script,
            arguments: [],
            diagnosticCapacity: 4_096
        )

        XCTAssertEqual(outcome.exitStatus, 0)
        XCTAssertEqual(outcome.stdout.data.count, 4_096)
        XCTAssertEqual(outcome.stderr.data.count, 4_096)
        XCTAssertGreaterThanOrEqual(outcome.stdout.observedByteCount, 1_048_576)
        XCTAssertGreaterThanOrEqual(outcome.stderr.observedByteCount, 1_048_576)
        XCTAssertTrue(outcome.stdout.truncated)
        XCTAssertTrue(outcome.stderr.truncated)
    }

    func testCancellationWaitsForSIGTERMExitAndReapsChild() async throws {
        let fixture = try makeExecutableScript(boundedSpinBody(termTrap: "trap 'exit 0' TERM"))
        let pidFile = fixture.directory.appending(path: "pid")
        defer {
            reapChildProcessGroup(publishedAt: pidFile)
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let task = Task {
            try await TraceStreamerProcessParser.run(
                executable: fixture.script,
                arguments: [pidFile.path],
                terminationGracePeriod: 0.25
            )
        }
        let pid = try await waitForPID(at: pidFile)
        task.cancel()
        let outcome = try await task.value

        XCTAssertTrue(outcome.cancelled)
        XCTAssertFalse(outcome.escalatedToSIGKILL)
        XCTAssertEqual(Darwin.kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testCancellationEscalatesIgnoredSIGTERMAndReapsChild() async throws {
        let fixture = try makeExecutableScript(boundedSpinBody(termTrap: "trap '' TERM"))
        let pidFile = fixture.directory.appending(path: "pid")
        defer {
            reapChildProcessGroup(publishedAt: pidFile)
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        let task = Task {
            try await TraceStreamerProcessParser.run(
                executable: fixture.script,
                arguments: [pidFile.path],
                terminationGracePeriod: 0.05
            )
        }
        let pid = try await waitForPID(at: pidFile)
        task.cancel()
        let outcome = try await task.value

        XCTAssertTrue(outcome.cancelled)
        XCTAssertTrue(outcome.escalatedToSIGKILL)
        XCTAssertEqual(Darwin.kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    /// Starts a fixture child directly, outside the parser, so the test owns
    /// the only handle to it. Returns once the child has published its PID.
    private func startUnparentedFixture(
        body: String
    ) async throws -> (process: Process, pid: pid_t, pidFile: URL, directory: URL) {
        let fixture = try makeExecutableScript(body)
        let pidFile = fixture.directory.appending(path: "pid")
        let process = Process()
        process.executableURL = fixture.script
        process.arguments = [pidFile.path]
        try process.run()
        do {
            let pid = try await waitForPID(at: pidFile)
            return (process, pid, pidFile, fixture.directory)
        } catch {
            // The child that never published a PID may still be running.
            reapChildProcessGroup(publishedAt: pidFile)
            process.terminate()
            try? FileManager.default.removeItem(at: fixture.directory)
            throw error
        }
    }

    /// Waits for a fixture child to leave the process table.
    ///
    /// `Process.waitUntilExit` spins the calling thread's run loop, and off the
    /// main thread that run loop has no input source to wake it: it keeps
    /// blocking in `mach_msg` long after the child is gone. Polling the
    /// observed state instead cannot outlast the deadline, so a regression
    /// fails these tests rather than hanging the whole run.
    private func waitForExit(of process: Process, within duration: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: duration)
        while process.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return !process.isRunning
    }

    func testFixtureCleanupReapsAChildThatNothingElseTerminated() async throws {
        // `trap '' TERM` makes the child survive everything short of the
        // process-group SIGKILL, which is the signal cleanup must actually send.
        let child = try await startUnparentedFixture(body: boundedSpinBody(termTrap: "trap '' TERM"))
        defer {
            reapChildProcessGroup(publishedAt: child.pidFile)
            try? FileManager.default.removeItem(at: child.directory)
        }

        XCTAssertEqual(Darwin.kill(child.pid, 0), 0)
        XCTAssertEqual(
            getpgid(child.pid),
            child.pid,
            "cleanup signals the negative PID, which only reaches the child if "
                + "Process still starts each one in its own process group"
        )

        reapChildProcessGroup(publishedAt: child.pidFile)

        let exited = try await waitForExit(of: child.process, within: .seconds(20))
        XCTAssertTrue(exited, "cleanup must terminate the child it signalled")
        XCTAssertEqual(Darwin.kill(child.pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testLeakedFixtureChildExpiresWithoutBeingSignalled() async throws {
        // Nothing signals this child, so only the body's own deadline can end
        // it. Without that deadline it is exactly the orphan that survives a
        // killed test run and spins a core until the host is rebooted.
        let child = try await startUnparentedFixture(
            body: boundedSpinBody(termTrap: "trap '' TERM", lifetimeSeconds: 1))
        defer {
            reapChildProcessGroup(publishedAt: child.pidFile)
            try? FileManager.default.removeItem(at: child.directory)
        }

        // `terminationStatus` traps while the process is still running, so a
        // regression has to fail here rather than take the runner down with it.
        guard try await waitForExit(of: child.process, within: .seconds(20)) else {
            return XCTFail("an unsignalled fixture child must expire on its own deadline")
        }
        XCTAssertEqual(child.process.terminationStatus, 0)
    }

    func testProcessOutcomeRejectsFailureMissingGarbageAndSymlinkOutput() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-output-validation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let failed = try await TraceStreamerProcessParser.run(
            executable: URL(filePath: "/usr/bin/false"),
            arguments: []
        )
        XCTAssertThrowsError(
            try TraceStreamerProcessParser.validateProcessOutcome(
                failed,
                outputURL: directory.appending(path: "missing.sqlite")
            )
        ) { error in
            XCTAssertEqual((error as? ArkTraceError)?.code, .traceParseFailed)
            XCTAssertEqual((error as? ArkTraceError)?.details["exitStatus"], "1")
        }

        let succeeded = try await TraceStreamerProcessParser.run(
            executable: URL(filePath: "/usr/bin/true"),
            arguments: []
        )
        let missing = directory.appending(path: "missing.sqlite")
        XCTAssertThrowsError(
            try TraceStreamerProcessParser.validateProcessOutcome(succeeded, outputURL: missing)
        )

        let garbage = directory.appending(path: "garbage.sqlite")
        try Data("not sqlite".utf8).write(to: garbage)
        let status = URL(filePath: garbage.path + ".ohos.ts")
        try Data(repeating: 0x78, count: 100_000).write(to: status)
        XCTAssertThrowsError(
            try TraceStreamerProcessParser.validateProcessOutcome(succeeded, outputURL: garbage)
        ) { error in
            let error = error as? ArkTraceError
            XCTAssertEqual(error?.code, .traceParseFailed)
            XCTAssertEqual(error?.details["statusCapturedBytes"], "65536")
            XCTAssertEqual(error?.details["statusTruncated"], "true")
            XCTAssertFalse(error?.details.values.contains { $0.contains(directory.path) } == true)
        }

        let target = directory.appending(path: "target.sqlite")
        try (Data("SQLite format 3".utf8) + Data([0])).write(to: target)
        let symlink = directory.appending(path: "symlink.sqlite")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
        XCTAssertThrowsError(
            try TraceStreamerProcessParser.validateProcessOutcome(succeeded, outputURL: symlink)
        )
    }

    private func waitForPreparedSnapshots(in directory: URL) async throws -> Bool {
        for _ in 0..<2_000 {
            let children =
                (try? FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil
                )) ?? []
            for child in children where child.lastPathComponent.hasPrefix(".arktrace-parser-") {
                let executable = child.appending(path: "trace_streamer")
                let source = child.appending(path: "source.trace")
                let executableMode =
                    (try? FileManager.default.attributesOfItem(
                        atPath: executable.path)[.posixPermissions] as? NSNumber)?.intValue
                let sourceMode =
                    (try? FileManager.default.attributesOfItem(
                        atPath: source.path)[.posixPermissions] as? NSNumber)?.intValue
                if executableMode == 0o500, sourceMode == 0o400 {
                    return true
                }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    private static func parseOutcome(
        parser: TraceStreamerProcessParser,
        source: URL,
        destination: URL
    ) async -> ParseOutcome {
        do {
            _ = try await parse(parser: parser, source: source, destination: destination)
            return .success
        } catch let error as ArkTraceError where error.code == .invalidArgument {
            return .invalidArgument
        } catch {
            return .unexpected
        }
    }

    nonisolated private static func parse(
        parser: TraceStreamerProcessParser,
        source: URL,
        destination: URL
    ) async throws -> ParsedTrace {
        try await parser.parse(
            source: source,
            destination: destination,
            progress: nil,
            prepareDatabase: { _, progress in
                progress?(.validating)
                progress?(.indexing)
                return TraceDatabasePreparationResult(
                    schemaAdapterVersion: "test",
                    schemaFingerprint: String(repeating: "0", count: 64),
                    indexVersion: 1,
                    upstreamDatabaseSHA256: String(repeating: "0", count: 64),
                    upstreamDatabaseByteCount: 1
                )
            }
        )
    }

    func testValidBinaryAndManifestProduceCompleteIdentity() async throws {
        try requirePinnedFiles()
        let manifest = try TraceStreamerManifest.load(from: Self.manifestURL)
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)
        let identity = try await parser.identity()

        XCTAssertEqual(identity.name, manifest.name)
        XCTAssertEqual(identity.reportedVersion, manifest.reportedVersion)
        XCTAssertEqual(identity.binarySHA256, manifest.binarySHA256)
        XCTAssertEqual(identity.upstreamRepository, manifest.upstreamRepository)
        XCTAssertEqual(identity.upstreamRevision, manifest.upstreamRevision)
        XCTAssertEqual(identity.architecture, manifest.architecture)
        XCTAssertEqual(identity.adapterVersion, manifest.adapterVersion)
        XCTAssertEqual(identity.buildRecipeVersion, manifest.buildRecipeVersion)

        let encoded = String(decoding: try JSONEncoder().encode(identity), as: UTF8.self)
        XCTAssertFalse(encoded.contains(Self.binaryURL.path))
        XCTAssertFalse(encoded.contains(Self.repoRoot.path))
    }

    func testIdentityCancellationAfterVerificationIsTypedAndCleansSnapshot() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: copy.binary,
            identitySnapshotParentDirectory: copy.directory,
            identityVerificationHook: { barrier.pauseUntilReleased() },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await parser.identity()
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .preparing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cancelled)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: copy.directory.path)
        XCTAssertFalse(
            leftovers.contains { $0.hasPrefix(".arktrace-identity-") },
            "cancelled identity verification must remove its private snapshot"
        )
    }

    func testIdentityCancellationDuringCleanupIsTypedAndCleansSnapshot() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: copy.binary,
            identitySnapshotParentDirectory: copy.directory,
            identityCleanupHook: { barrier.pauseUntilReleased() },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await parser.identity()
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .preparing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? ParseOutcome.unexpected
        }

        XCTAssertEqual(outcome, .cancelled)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: copy.directory.path)
        XCTAssertFalse(
            leftovers.contains { $0.hasPrefix(".arktrace-identity-") },
            "identity snapshot must already be deleted when cleanup resumes"
        )
    }

    func testCancelledIdentityReportsCleanupFailureWhenSnapshotCannotBeRemoved() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: copy.binary,
            identitySnapshotParentDirectory: copy.directory,
            identityCleanupHook: { barrier.pauseUntilReleased() },
            cleanupRemovalHook: { url in
                if url.lastPathComponent.hasPrefix(".arktrace-identity-") {
                    throw InjectedFailure.cleanup
                }
            },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await parser.identity()
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .traceParseFailed
                    && error.stage == .preparing
                    && error.details["reason"] == "identityCleanupFailed"
                {
                    return .cleanupFailed
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cleanupFailed)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: copy.directory.path)
        XCTAssertTrue(
            leftovers.contains { $0.hasPrefix(".arktrace-identity-") },
            "failed cleanup must be reported instead of returning CANCELLED"
        )
    }

    func testBinaryByteModificationFailsHashValidation() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }

        let handle = try FileHandle(forWritingTo: copy.binary)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()

        let parser = try TraceStreamerProcessParser(executableURL: copy.binary)
        await assertIdentityMismatch {
            _ = try await parser.identity()
        }
    }

    func testManifestIdentityDriftFailsClosed() async throws {
        let driftCases: [(String, Any)] = [
            ("binarySHA256", String(repeating: "0", count: 64)),
            ("upstreamRepository", "https://example.invalid/trace_streamer.git"),
            ("upstreamRevision", String(repeating: "1", count: 40)),
            ("architecture", "x86_64"),
            ("adapterVersion", "999"),
            ("buildRecipeVersion", "999"),
        ]

        for (field, value) in driftCases {
            let copy = try makeWorkingCopy()
            defer { try? FileManager.default.removeItem(at: copy.directory) }
            try updateManifest(at: copy.manifest) { $0[field] = value }
            let parser = try TraceStreamerProcessParser(executableURL: copy.binary)
            await assertIdentityMismatch {
                _ = try await parser.identity()
            }
        }
    }

    func testReportedVersionDriftFailsClosed() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        try updateManifest(at: copy.manifest) { $0["reportedVersion"] = "999.0" }

        let parser = try TraceStreamerProcessParser(executableURL: copy.binary)
        await assertIdentityMismatch {
            _ = try await parser.identity()
        }
    }

    func testMalformedMissingAndUnknownManifestFieldsFailClosed() async throws {
        for mutation in 0..<3 {
            let copy = try makeWorkingCopy()
            defer { try? FileManager.default.removeItem(at: copy.directory) }
            switch mutation {
            case 0:
                try Data("{not-json".utf8).write(to: copy.manifest, options: .atomic)
            case 1:
                try updateManifest(at: copy.manifest) { $0.removeValue(forKey: "binarySHA256") }
            default:
                try updateManifest(at: copy.manifest) { $0["unexpectedField"] = true }
            }

            let parser = try TraceStreamerProcessParser(executableURL: copy.binary)
            await assertIdentityMismatch {
                _ = try await parser.identity()
            }
        }
    }

    func testExecutableSymlinkResolvesToCanonicalBinaryAndManifest() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-symlink-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appending(path: "trace_streamer")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: Self.binaryURL)

        let identity = try await TraceStreamerProcessParser(executableURL: link).identity()
        XCTAssertEqual(identity.binarySHA256.count, 64)
        XCTAssertEqual(identity.architecture, "arm64")
    }

    func testMachOArchitectureComesFromBinaryHeader() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-macho-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let arm64 = directory.appending(path: "arm64")
        try Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01]).write(to: arm64)
        let x8664Binary = directory.appending(path: "x86_64")
        try Data([0xcf, 0xfa, 0xed, 0xfe, 0x07, 0x00, 0x00, 0x01]).write(to: x8664Binary)

        XCTAssertEqual(try TraceStreamerBinaryInspector.architecture(at: arm64), "arm64")
        XCTAssertEqual(try TraceStreamerBinaryInspector.architecture(at: x8664Binary), "x86_64")
    }

    func testDriftDetectedAfterInitializationBeforeDestinationMutation() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        guard FileManager.default.isReadableFile(atPath: Self.fixtureURL.path) else {
            throw XCTSkip("real trace fixture is unavailable")
        }
        let parser = try TraceStreamerProcessParser(executableURL: copy.binary)

        let handle = try FileHandle(forWritingTo: copy.binary)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        let destination = copy.directory.appending(path: "new.sqlite")

        await assertIdentityMismatch {
            _ = try await Self.parse(
                parser: parser,
                source: Self.fixtureURL,
                destination: destination
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testSourceCannotBeUsedAsDestinationAndIsNeverDeleted() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-source-destination-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.htrace")
        let original = try Data(contentsOf: Self.fixtureURL)
        try original.write(to: source)
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)

        do {
            _ = try await Self.parse(parser: parser, source: source, destination: source)
            XCTFail("expected destination rejection")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertEqual(error.details["reason"], "sameAsSource")
        }
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testSourceSymlinkResolvesOnceToImmutableSnapshotWithoutMutatingTarget() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-source-symlink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appending(path: "source-target.htrace")
        let original = try Data(contentsOf: Self.fixtureURL)
        try original.write(to: target)
        let sourceLink = directory.appending(path: "source-link.htrace")
        try FileManager.default.createSymbolicLink(at: sourceLink, withDestinationURL: target)
        let destination = directory.appending(path: "trace.sqlite")

        let parsed = try await Self.parse(
            parser: try TraceStreamerProcessParser(executableURL: Self.binaryURL),
            source: sourceLink,
            destination: destination
        )

        XCTAssertEqual(parsed.sourceSHA256, sha256(original))
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceLink.path))
    }

    func testExistingDestinationIsNeverOverwrittenOrDeleted() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-existing-destination-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let sentinel = Data("caller-owned".utf8)
        try sentinel.write(to: destination)
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)

        do {
            _ = try await Self.parse(
                parser: parser,
                source: Self.fixtureURL,
                destination: destination
            )
            XCTFail("expected destination rejection")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertEqual(error.details["reason"], "alreadyExists")
        }
        XCTAssertEqual(try Data(contentsOf: destination), sentinel)
    }

    func testExistingReadyMetadataSidecarIsNeverOverwrittenOrDeleted() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-existing-sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let sidecar = URL(filePath: destination.path + ".arktrace.json")
        let sentinel = Data("caller-owned-sidecar".utf8)
        try sentinel.write(to: sidecar)
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)

        do {
            _ = try await Self.parse(
                parser: parser,
                source: Self.fixtureURL,
                destination: destination
            )
            XCTFail("expected destination sidecar rejection")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .invalidArgument)
            XCTAssertEqual(error.details["reason"], "alreadyExists")
        }
        XCTAssertEqual(try Data(contentsOf: sidecar), sentinel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testConcurrentParsesCannotClaimTheSameDestination() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-shared-destination-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)

        async let first = Self.parseOutcome(
            parser: parser,
            source: Self.fixtureURL,
            destination: destination
        )
        async let second = Self.parseOutcome(
            parser: parser,
            source: Self.fixtureURL,
            destination: destination
        )
        let outcomes = await [first, second]

        XCTAssertEqual(outcomes.filter { $0 == .success }.count, 1)
        XCTAssertEqual(outcomes.filter { $0 == .invalidArgument }.count, 1)
        XCTAssertFalse(outcomes.contains(.unexpected))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testParseUsesPrivateImmutableSourceAndBinarySnapshots() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        let source = copy.directory.appending(path: "source.htrace")
        let sourceBytes = try Data(contentsOf: Self.fixtureURL)
        try sourceBytes.write(to: source)
        let destination = copy.directory.appending(path: "trace.sqlite")
        let parser = try TraceStreamerProcessParser(executableURL: copy.binary)

        async let parsing = Self.parse(
            parser: parser,
            source: source,
            destination: destination
        )
        let snapshotsReady = try await waitForPreparedSnapshots(in: copy.directory)
        XCTAssertTrue(
            snapshotsReady,
            "parser must expose fully prepared private snapshots before launch"
        )

        try Data("mutated source".utf8).write(to: source, options: .atomic)
        try Data("mutated binary".utf8).write(to: copy.binary, options: .atomic)

        let parsed = try await parsing
        XCTAssertEqual(parsed.sourceSHA256, sha256(sourceBytes))
        XCTAssertEqual(parsed.sourceByteCount, Int64(sourceBytes.count))
        XCTAssertEqual(
            parsed.parser.binarySHA256,
            try TraceStreamerManifest.load(from: copy.manifest).binarySHA256
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: parsed.databaseURL.path))
    }

    func testCancellationDuringSourceSnapshotCleansPartialPreparation() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        let source = copy.directory.appending(path: "source.htrace")
        let sourceBytes = try Data(contentsOf: Self.fixtureURL)
        try sourceBytes.write(to: source, options: .withoutOverwriting)
        let sourceHash = sha256(sourceBytes)
        let destination = copy.directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: copy.binary,
            preparationChunkHook: { barrier.pauseUntilReleased() },
            finalizationHook: nil
        )

        let outcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: source,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .preparing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }
        XCTAssertEqual(outcome, .cancelled)

        XCTAssertEqual(sha256(try Data(contentsOf: source)), sourceHash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path + ".arktrace.json")
        )
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: copy.directory.path)
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".arktrace-parser-") })
        XCTAssertFalse(leftovers.contains(".trace.sqlite.arktrace-claim"))
    }

    func testCancellationDuringFinalVerificationNeverPromotesDestination() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-finalize-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()

        let outcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    let parser = try TraceStreamerProcessParser(
                        executableURL: Self.binaryURL,
                        finalizationHook: { barrier.pauseUntilReleased() }
                    )
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .parsing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: destination.path + ".arktrace.json"
                ),
                "Ready marker and metadata must remain invisible before finalization"
            )
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(leftovers.isEmpty, "partial DB and destination claim must be cleaned")
    }

    func testCancellationDuringPostPromotionCleanupRollsBackOwnedReadyFiles() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-post-promote-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: Self.binaryURL,
            parseCleanupHook: { barrier.pauseUntilReleased() },
            finalizationHook: nil
        )

        let outcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .parsing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: destination.path + ".arktrace.json")
            )
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path + ".arktrace.json")
        )
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(leftovers.isEmpty, "Ready, claim, and work directory must be removed")
    }

    func testCancellationAtFinalReturnBoundaryRollsBackOwnedReadyFiles() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-final-boundary-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: Self.binaryURL,
            parseFinalBoundaryHook: { barrier.pauseUntilReleased() },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .parsing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: destination.path + ".arktrace.json")
            )
            let published = try? FileManager.default.contentsOfDirectory(
                atPath: directory.path
            ).sorted()
            XCTAssertEqual(
                published,
                [destination.lastPathComponent, destination.lastPathComponent + ".arktrace.json"]
            )
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".arktrace.json"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(leftovers.isEmpty, "final-boundary cancellation must rollback Ready")
    }

    func testCancelledRollbackProbeFailureKeepsReadyPrivateAndReportsStableFailure()
        async throws
    {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-probe-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: Self.binaryURL,
            parseFinalBoundaryHook: { barrier.pauseUntilReleased() },
            ownedIdentityProbeHook: { url in
                if url == destination { throw InjectedFailure.cleanup }
            },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .traceParseFailed
                    && error.stage == .parsing
                    && error.details == ["reason": "readyRollbackFailed"]
                    && !error.message.contains(directory.path)
                    && !error.details.values.contains(where: { $0.contains(directory.path) })
                {
                    return .cleanupFailed
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cleanupFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".arktrace.json"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers.count, 1)
        XCTAssertTrue(leftovers[0].hasPrefix(".arktrace-rollback-"))
    }

    func testPostPromotionRollbackDoesNotDeleteReplacementsCreatedAfterOwnershipMatch()
        async throws
    {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-post-promote-replaced-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let metadata = URL(filePath: destination.path + ".arktrace.json")
        let databaseReplacement = Data("replacement database owned by another session".utf8)
        let metadataReplacement = Data("replacement metadata owned by another session".utf8)
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: Self.binaryURL,
            parseCleanupHook: { barrier.pauseUntilReleased() },
            ownedRemovalHook: { url in
                let replacement: Data
                if url == destination {
                    replacement = databaseReplacement
                } else if url == metadata {
                    replacement = metadataReplacement
                } else {
                    throw InjectedFailure.cleanup
                }
                // The hook runs after the promoted inode has been atomically
                // quarantined and matched, but before that private inode is
                // unlinked. This is the old lstat -> remove TOCTOU window.
                try replacement.write(to: url, options: .withoutOverwriting)
            },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .cancelled && error.stage == .parsing
                {
                    return .cancelled
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? ParseOutcome.unexpected
        }

        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(try Data(contentsOf: destination), databaseReplacement)
        XCTAssertEqual(try Data(contentsOf: metadata), metadataReplacement)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(leftovers, [destination.lastPathComponent, metadata.lastPathComponent])
    }

    func testCancelledParseReportsStagingCleanupFailureAndRollsBackReady() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-cleanup-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: Self.binaryURL,
            parseCleanupHook: { barrier.pauseUntilReleased() },
            cleanupRemovalHook: { url in
                if url.lastPathComponent.hasPrefix(".arktrace-parser-") {
                    throw InjectedFailure.cleanup
                }
            },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .traceParseFailed
                    && error.stage == .parsing
                    && error.details["reason"] == "stagingCleanupFailed"
                {
                    return .cleanupFailed
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cleanupFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".arktrace.json"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers.count, 1)
        XCTAssertTrue(leftovers[0].hasPrefix(".arktrace-parser-"))
    }

    func testCancelledParseReportsReadyRollbackFailureAndKeepsPrivateQuarantine()
        async throws
    {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-rollback-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let barrier = CancellationBarrier()
        let parser = try TraceStreamerProcessParser(
            executableURL: Self.binaryURL,
            parseCleanupHook: { barrier.pauseUntilReleased() },
            ownedRemovalHook: { url in
                if url == destination { throw InjectedFailure.cleanup }
            },
            finalizationHook: nil
        )

        let outcome: ParseOutcome = await withTaskGroup(of: ParseOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await Self.parse(
                        parser: parser,
                        source: Self.fixtureURL,
                        destination: destination
                    )
                    return .success
                } catch let error as ArkTraceError
                    where
                    error.code == .traceParseFailed
                    && error.stage == .parsing
                    && error.details["reason"] == "readyRollbackFailed"
                {
                    return .cleanupFailed
                } catch {
                    return .unexpected
                }
            }
            await barrier.waitUntilReached()
            group.cancelAll()
            barrier.resume()
            return await group.next() ?? .unexpected
        }

        XCTAssertEqual(outcome, .cleanupFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".arktrace.json"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers.count, 1)
        XCTAssertTrue(leftovers[0].hasPrefix(".arktrace-rollback-"))
    }

    func testDatabasePreparationFailureNeverPromotesReadyArtifacts() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-preparation-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appending(path: "trace.sqlite")
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)

        do {
            _ = try await parser.parse(
                source: Self.fixtureURL,
                destination: destination,
                progress: nil,
                prepareDatabase: { _, progress in
                    progress?(.validating)
                    throw ArkTraceError(
                        code: .traceSchemaUnsupported,
                        stage: .validating,
                        message: "Injected staging validation failure"
                    )
                }
            )
            XCTFail("preparation failure must not return a Ready database")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .traceSchemaUnsupported)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path + ".arktrace.json")
        )
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testStagingFoundationErrorIsTypedAndDoesNotLeakAbsolutePath() async throws {
        try requirePinnedFiles()
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-denied-staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let parser = try TraceStreamerProcessParser(executableURL: Self.binaryURL)

        do {
            _ = try await Self.parse(
                parser: parser,
                source: Self.fixtureURL,
                destination: directory.appending(path: "trace.sqlite")
            )
            XCTFail("expected staging error")
        } catch let error as ArkTraceError {
            let visible = ([error.message] + error.details.flatMap { [$0.key, $0.value] })
                .joined(separator: " ")
            XCTAssertFalse(visible.contains(directory.path))
        } catch {
            XCTFail("filesystem failures must be normalized to ArkTraceError")
        }
    }

    func testErrorsDoNotExposeAbsolutePaths() async throws {
        let copy = try makeWorkingCopy()
        defer { try? FileManager.default.removeItem(at: copy.directory) }
        try Data("invalid".utf8).write(to: copy.manifest, options: .atomic)

        do {
            let parser = try TraceStreamerProcessParser(executableURL: copy.binary)
            _ = try await parser.identity()
            XCTFail("expected identity mismatch")
        } catch let error as ArkTraceError {
            let visible = ([error.message] + error.details.flatMap { [$0.key, $0.value] })
                .joined(separator: " ")
            XCTAssertFalse(visible.contains(copy.directory.path))
            XCTAssertFalse(visible.contains(Self.repoRoot.path))
        }
    }

    func testResolverIgnoresFakeBinaryOnPATH() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "arktrace-path-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fake = directory.appending(path: "trace_streamer")
        try Data("#!/bin/sh\nexit 99\n".utf8).write(to: fake)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fake.path)

        // The planted binary sits in a directory a caller could easily put on
        // PATH. Asserting against the resolver's own candidate list says the
        // same thing as mutating PATH would, without the process-global write:
        // the environment is shared, so setenv here races every other test that
        // spawns a subprocess.
        let resolver = TraceStreamerResolver(
            appBundleURL: directory.appending(path: "Missing.app"),
            cliExecutableURL: directory.appending(path: "install/bin/arktrace")
        )
        let candidates = resolver.candidateExecutableURLs().map(\.standardizedFileURL.path)
        XCTAssertFalse(candidates.contains(fake.standardizedFileURL.path))
        XCTAssertFalse(candidates.contains { $0 == directory.standardizedFileURL.path })
        XCTAssertThrowsError(try resolver.resolve()) { error in
            XCTAssertEqual((error as? ArkTraceError)?.code, .traceStreamerUnavailable)
        }
    }

    func testResolverUsesOnlyDocumentedFixedLayouts() {
        let app = URL(filePath: "/Applications/ArkTrace.app")
        XCTAssertEqual(
            TraceStreamerResolver.appBundleExecutableURL(bundleURL: app).path,
            "/Applications/ArkTrace.app/Contents/Helpers/trace_streamer"
        )
        XCTAssertEqual(
            TraceStreamerResolver.appBundleManifestURL(bundleURL: app).path,
            "/Applications/ArkTrace.app/Contents/Resources/TraceStreamer/manifest.json"
        )
        XCTAssertEqual(
            TraceStreamerResolver.cliLibexecURL(
                cliExecutableURL: URL(filePath: "/usr/local/bin/arktrace"))?.path,
            "/usr/local/libexec/arktrace/trace_streamer"
        )
        XCTAssertNil(
            TraceStreamerResolver.cliLibexecURL(
                cliExecutableURL: URL(filePath: "/tmp/arktrace")))
    }

    @MainActor
    func testInitializerDefersAllFilesystemValidationToAsyncIdentity() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appending(path: "missing-\(UUID().uuidString)/trace_streamer")
        let parser = try TraceStreamerProcessParser(executableURL: missing)

        do {
            _ = try await parser.identity()
            XCTFail("expected unavailable parser")
        } catch let error as ArkTraceError {
            XCTAssertEqual(error.code, .traceStreamerUnavailable)
            XCTAssertEqual(error.stage, .preparing)
        }
    }
}
