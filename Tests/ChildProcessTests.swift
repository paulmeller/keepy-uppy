import XCTest

/// `keepy-uppy run`'s child, against real processes. `CLI/ChildProcess.swift` is
/// compiled into this bundle (see `project.yml`), so there is no import.
///
/// Nothing here talks to the daemon.
final class ChildProcessTests: XCTestCase {
    private func sh(_ script: String) -> Result<Int32, ChildProcess.LaunchError> {
        ChildProcess.run(["/bin/sh", "-c", script])
    }

    func testTheChildsExitStatusIsPassedThrough() {
        XCTAssertEqual(ChildProcess.run(["true"]), .success(0))
        XCTAssertEqual(ChildProcess.run(["false"]), .success(1))
        XCTAssertEqual(sh("exit 42"), .success(42))
        XCTAssertEqual(sh("exit 255"), .success(255))
    }

    func testAChildKilledByASignalReportsWhatAShellWould() {
        XCTAssertEqual(sh("kill -KILL $$"), .success(137))
        XCTAssertEqual(sh("kill -TERM $$"), .success(143))
    }

    /// The wrapper ignores these signals itself, and "ignored" survives exec. If
    /// it leaked, the child would shrug off its own Ctrl-C and exit 3 here.
    func testTheChildDoesNotInheritTheWrappersIgnoredSignals() {
        XCTAssertEqual(sh("kill -INT $$; exit 3"), .success(130))
        XCTAssertEqual(sh("kill -HUP $$; exit 3"), .success(129))
    }

    /// No shell sits between the arguments and the program, so nothing in them
    /// is interpreted.
    func testArgumentsReachTheProgramVerbatim() {
        XCTAssertEqual(ChildProcess.run(["/bin/test", "$HOME; exit 9", "=", "$HOME; exit 9"]), .success(0))
        XCTAssertEqual(ChildProcess.run(["/bin/sh", "-c", "[ \"$1\" = '--notify' ] && [ -z \"$2\" ] && [ $# -eq 2 ]",
                                         "sh", "--notify", ""]), .success(0))
    }

    func testACommandThatCannotStartUsesTheConventionalStatuses() {
        let missing = ChildProcess.run(["keepy-uppy-no-such-command"])
        XCTAssertEqual(missing, .failure(.notFound))
        XCTAssertEqual(ChildProcess.LaunchError.notFound.exitStatus, 127)

        let directory = ChildProcess.run(["/usr"])
        XCTAssertEqual(directory, .failure(.cannotRun(errno: EACCES)))
        XCTAssertEqual(ChildProcess.LaunchError.cannotRun(errno: EACCES).exitStatus, 126)
    }

    /// **The reason this is not `Foundation.Process`.** A child in a group of its
    /// own is a background job to the terminal, and is stopped the moment it
    /// reads from it.
    func testTheChildStaysInThisProcessGroup() {
        XCTAssertEqual(sh("[ \"$(ps -o pgid= -p $$ | tr -d ' ')\" = \"\(getpgrp())\" ]"), .success(0))
    }

    /// The whole path, for real: the child signals its parent (this process, as
    /// it would be the wrapper) and exits 7 only if that came back to it. The
    /// loop bounds it, so a signal that never arrives is a 9 and not a hang.
    func testASignalSentToTheWrapperReachesTheChild() {
        for name in ["TERM", "HUP"] {
            XCTAssertEqual(sh("""
                trap 'exit 7' \(name)
                kill -\(name) $PPID
                i=0; while [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done
                exit 9
                """), .success(7), name)
        }
    }

    func testSignalHandlingIsPutBackAfterwards() {
        let before = signal(SIGTERM, SIG_DFL)
        defer { signal(SIGTERM, before) }
        XCTAssertEqual(ChildProcess.run(["true"]), .success(0))
        let after = signal(SIGTERM, SIG_DFL)
        XCTAssertEqual(unsafeBitCast(after, to: Int.self), unsafeBitCast(SIG_DFL, to: Int.self))
    }

    /// Ctrl-C already reaches the child from the terminal. Forwarding it too
    /// would deliver two, and a second one makes many tools abandon their
    /// clean-up.
    func testAKeystrokeIsNotDeliveredTwice() {
        for keystroke in [SIGINT, SIGQUIT] {
            XCTAssertFalse(ChildProcess.shouldForward(keystroke, inForegroundGroup: true))
            XCTAssertTrue(ChildProcess.shouldForward(keystroke, inForegroundGroup: false),
                          "with no terminal, nobody else has told the child")
        }
        for other in [SIGTERM, SIGHUP] {
            XCTAssertTrue(ChildProcess.shouldForward(other, inForegroundGroup: true))
            XCTAssertTrue(ChildProcess.shouldForward(other, inForegroundGroup: false))
        }
    }
}
