import XCTest
@testable import KeepyUppy

/// Everything here happens in a temporary home. The real `~/.claude`, `~/.codex`
/// and `~/.gemini` are somebody's working configuration.
final class AgentHookInstallerTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let files = FileManager.default
    private var home = ""
    private var cli: String { home + "/Keepy Uppy.app/keepy-uppy" }
    private var installer: AgentHookInstaller { make() }

    private func make(cliPath: String? = nil, environment: [String: String] = [:]) -> AgentHookInstaller {
        AgentHookInstaller(home: home, environment: environment, cliPath: cliPath ?? cli)
    }

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "ku-hooks-" + UUID().uuidString
        try writeCLI("#!/bin/sh\n")
    }

    override func tearDownWithError() throws {
        try files.removeItem(atPath: home)
    }

    private func writeCLI(_ script: String) throws {
        try write(script, to: cli)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli)
    }

    private func write(_ text: String, to path: String) throws {
        try files.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                  withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func text(_ tool: AgentHookTool) throws -> String {
        try String(contentsOfFile: installer.configPath(tool), encoding: .utf8)
    }

    @discardableResult
    private func run(_ action: AgentHookInstaller.Action, _ tool: AgentHookTool) throws -> String? {
        try installer.apply(installer.plan(action, tool), now: t0)
    }

    private func backups(_ tool: AgentHookTool) throws -> [String] {
        try files.contentsOfDirectory(
            atPath: (installer.configPath(tool) as NSString).deletingLastPathComponent)
            .filter { $0.contains("backup") }
    }

    /// Key order, an escaped slash, an odd number and other people's hooks —
    /// one of which shares an event with ours and mentions keepy-uppy.
    private let existing = #"""
    {
        "zeta": "a\/b",
        "model": "opus",
        "ratio": 1.50,
        "hooks": {
            "Stop": [
                {
                    "hooks": [
                        {
                            "type": "command",
                            "command": "keepy-uppy finished --tool claude-code"
                        }
                    ]
                }
            ],
            "PostToolUse": []
        },
        "alpha": null
    }

    """#

    // MARK: Install and remove

    func testInstallingAndRemovingLeavesTheFileExactlyAsItWas() throws {
        try write(existing, to: installer.configPath(.claudeCode))
        XCTAssertEqual(installer.status(.claudeCode), .notInstalled)

        try run(.install, .claudeCode)
        XCTAssertEqual(installer.status(.claudeCode), .installed)
        let installed = try text(.claudeCode)
        XCTAssertTrue(installed.contains(#""zeta": "a\/b""#))
        XCTAssertTrue(installed.contains(#""ratio": 1.50"#))
        XCTAssertTrue(installed.contains("keepy-uppy finished --tool claude-code"))

        try run(.remove, .claudeCode)
        XCTAssertEqual(try text(.claudeCode), existing)
        XCTAssertEqual(installer.status(.claudeCode), .notInstalled)
    }

    func testInstallingTwiceChangesNothingTheSecondTime() throws {
        for tool in AgentHookTool.allCases {
            try run(.install, tool)
            let once = try text(tool)
            XCTAssertFalse(try installer.plan(.install, tool).isChange, tool.rawValue)
            XCTAssertNil(try run(.install, tool))
            XCTAssertEqual(try text(tool), once)
            XCTAssertEqual(try backups(tool), [], "nothing existed to back up")
        }
    }

    /// What each tool reads back, in its own layout.
    func testEachToolGetsItsOwnEventsInItsOwnLayout() throws {
        func document(_ tool: AgentHookTool) throws -> [String: Any] {
            try run(.install, tool)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text(tool).utf8)) as? [String: Any])
        }
        let claude = try XCTUnwrap(document(.claudeCode)["hooks"] as? [String: [[String: Any]]])
        XCTAssertEqual(Set(claude.keys),
                       ["UserPromptSubmit", "PreToolUse", "Stop", "Notification", "SessionEnd"])
        XCTAssertEqual(claude["Notification"]?.first?["matcher"] as? String, "idle_prompt",
                       "a permission prompt must not count as idle")
        let handler = try XCTUnwrap((claude["Stop"]?.first?["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(handler["type"] as? String, "command")
        XCTAssertEqual(handler["timeout"] as? Int, 10)

        let codex = try XCTUnwrap(document(.codex)["hooks"] as? [String: Any])
        XCTAssertEqual(Set(codex.keys), ["UserPromptSubmit", "PreToolUse", "Stop"])

        let agy = try XCTUnwrap(document(.antigravity)["keepy-uppy"] as? [String: [[String: Any]]])
        XCTAssertEqual(Set(agy.keys), ["PreInvocation", "Stop"])
        XCTAssertNotNil(agy["Stop"]?.first?["command"], "handlers sit directly in the event here")
    }

    /// Our handler sharing a group with somebody else's, as an editor might
    /// leave it.
    func testRemovingTakesOnlyOurHandlerOutOfASharedGroup() throws {
        let ours = AgentHookTool.codex.command(for: .idle, cliPath: cli)
        let document = OrderedJSON.object([.init(rawKey: #""hooks""#, value: .object([
            OrderedJSON.member("Stop", .array([.object([OrderedJSON.member("hooks", .array([
                .object([OrderedJSON.member("command", .text(ours))]),
                .object([OrderedJSON.member("command", .text("theirs"))]),
            ]))])])),
        ]))])
        let result = AgentHookPatch.removing(from: document, tool: .codex)
        let handlers = result["hooks"]?["Stop"]?.elements?.first?["hooks"]?.elements
        XCTAssertEqual(handlers?.compactMap { $0["command"]?.textValue }, ["theirs"])
    }

    func testAMovedAppNeedsUpdatingAndUpdatingReplacesRatherThanAdds() throws {
        try write(existing, to: installer.configPath(.claudeCode))
        let elsewhere = home + "/old/keepy-uppy"
        try write("", to: elsewhere)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: elsewhere)
        let old = make(cliPath: elsewhere)
        try old.apply(old.plan(.install, .claudeCode), now: t0)
        XCTAssertEqual(installer.status(.claudeCode), .outdated)

        try run(.install, .claudeCode)
        XCTAssertEqual(installer.status(.claudeCode), .installed)
        XCTAssertFalse(try text(.claudeCode).contains(elsewhere))
        try run(.remove, .claudeCode)
        XCTAssertEqual(try text(.claudeCode), existing)
    }

    // MARK: Care with the file

    func testAChangeIsBackedUpFirstAndADryRunWritesNothing() throws {
        let path = installer.configPath(.claudeCode)
        try write(existing, to: path)
        let plan = try installer.plan(.install, .claudeCode)
        XCTAssertTrue(plan.isChange)
        XCTAssertTrue(plan.preview.contains("+"))
        XCTAssertFalse(plan.preview.contains(#""model""#), "only what is near a change")
        XCTAssertEqual(try text(.claudeCode), existing)
        XCTAssertEqual(try backups(.claudeCode), [])

        let first = try XCTUnwrap(installer.apply(plan, now: t0))
        XCTAssertEqual(try String(contentsOfFile: first, encoding: .utf8), existing)
        // Same second: must not overwrite the first, which has the original.
        let second = try XCTUnwrap(run(.remove, .claudeCode))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try String(contentsOfFile: first, encoding: .utf8), existing)
    }

    func testAFileThatCannotBeUnderstoodIsLeftAlone() throws {
        for (content, tool) in [("{ // comment\n}", AgentHookTool.claudeCode), (#"{"a": 1,}"#, .codex),
                                ("[1]", .claudeCode), (#"{"hooks": []}"#, .claudeCode),
                                (#"{"hooks": {"Stop": {}}}"#, .codex)] {
            try write(content, to: installer.configPath(tool))
            XCTAssertThrowsError(try installer.plan(.install, tool), content) {
                XCTAssertTrue(($0 as? AgentHookError)?.message.contains("left alone") == true, "\($0)")
            }
            XCTAssertEqual(try text(tool), content)
        }
        try write("{", to: installer.configPath(.codex))
        guard case .unreadable = installer.status(.codex) else { return XCTFail("must say so") }
    }

    func testAnEditMadeMeanwhileIsNotOverwritten() throws {
        let path = installer.configPath(.claudeCode)
        try write(existing, to: path)
        let plan = try installer.plan(.install, .claudeCode)
        try write("{}", to: path)
        XCTAssertThrowsError(try installer.apply(plan, now: t0)) {
            XCTAssertEqual($0 as? AgentHookError, .changedMeanwhile(path: path))
        }
        XCTAssertEqual(try text(.claudeCode), "{}")
    }

    /// Dotfiles repositories, and files holding keys.
    func testALinkStaysALinkAndPermissionsSurvive() throws {
        let real = home + "/dotfiles/settings.json"
        let path = installer.configPath(.claudeCode)
        try write("{}\n", to: real)
        try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: real)
        try files.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: path, withDestinationPath: real)

        try run(.install, .claudeCode)
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: path), real)
        XCTAssertTrue(try String(contentsOfFile: real, encoding: .utf8).contains(AgentHookTool.marker))
        XCTAssertEqual(try files.attributesOfItem(atPath: real)[.posixPermissions] as? Int, 0o640)
    }

    func testRemovingFromNothingCreatesNothing() throws {
        for tool in AgentHookTool.allCases {
            XCTAssertFalse(try installer.plan(.remove, tool).isChange)
            XCTAssertNil(try run(.remove, tool))
            XCTAssertFalse(files.fileExists(atPath: installer.configPath(tool)))
        }
    }

    func testHooksAreNotPointedAtACommandThatWillNotBeThere() throws {
        XCTAssertThrowsError(try make(cliPath: home + "/nowhere").plan(.install, .codex))
        XCTAssertThrowsError(try make(cliPath: "/private/var/folders/x/AppTranslocation/y/keepy-uppy")
            .plan(.install, .codex)) {
            XCTAssertEqual($0 as? AgentHookError, .temporaryLocation)
        }
        // But they can always be taken out.
        XCTAssertNoThrow(try make(cliPath: home + "/nowhere").plan(.remove, .codex))
    }

    // MARK: Finding things

    func testDetectionAndTheVariablesThatMoveSettings() throws {
        XCTAssertFalse(installer.isDetected(.claudeCode))
        try write("", to: home + "/.local/bin/claude")
        XCTAssertFalse(installer.isDetected(.claudeCode), "not executable")
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/.local/bin/claude")
        XCTAssertTrue(installer.isDetected(.claudeCode))
        XCTAssertFalse(installer.isDetected(.codex))

        let moved = make(environment: ["CLAUDE_CONFIG_DIR": "/c", "CODEX_HOME": "/x"])
        XCTAssertEqual(moved.configPath(.claudeCode), "/c/settings.json")
        XCTAssertEqual(moved.configPath(.codex), "/x/hooks.json")
    }

    func testTheSharedInstallerDoesNotUseTheRealHomeUnderTest() {
        let shared = AgentHookInstaller.forThisUser(cliPath: cli)
        for tool in AgentHookTool.allCases {
            XCTAssertTrue(shared.configPath(tool).hasPrefix(NSTemporaryDirectory()))
        }
    }

    // MARK: The command

    /// Run for real, by a shell, against a stand-in CLI in a directory with a
    /// space in its name: quoting is the part that reading cannot verify.
    func testTheInstalledCommandPassesItsArgumentsAndStaysSilentEvenOnFailure() throws {
        let log = home + "/log"
        try writeCLI("#!/bin/sh\necho \"$@\" > '\(log)'\ncat >> '\(log)'\necho noise; echo noise >&2; exit 2\n")

        func run(_ command: String) throws -> (output: String, status: Int32) {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            try process.run()
            input.fileHandleForWriting.write(Data("payload".utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (String(decoding: data, as: UTF8.self), process.terminationStatus)
        }

        let claude = try run(AgentHookTool.claudeCode.command(for: .active, cliPath: cli))
        XCTAssertEqual(claude.output, "")
        XCTAssertEqual(claude.status, 0)
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8),
                       "hook active --tool claude-code --key @stdin\npayload")

        XCTAssertEqual(try run(AgentHookTool.antigravity.command(for: .idle, cliPath: cli)).output, "{}\n")

        let missing = try run(AgentHookTool.codex.command(for: .idle, cliPath: home + "/it's gone"))
        XCTAssertEqual(missing.output, "")
        XCTAssertEqual(missing.status, 0, "a deleted app must not break the tool")
    }

    /// The installed command line is parsed by this very build's CLI.
    func testEveryInstalledCommandIsOneTheCLIAccepts() {
        for tool in AgentHookTool.allCases {
            for meaning in Set(tool.bindings.map(\.meaning)) {
                guard case .success(.hook(let request)) = parseCLIArguments(
                    ["hook", meaning.rawValue, "--tool", tool.rawValue, "--key", hookKeyFromStandardInput])
                else { XCTFail("\(tool) \(meaning)"); continue }
                XCTAssertFalse(request.notify, "the agent already announces a lease that ends")
            }
        }
    }

    // MARK: The row in Settings

    func testARowOffersOnlyWhatWouldWork() {
        func row(_ status: AgentHookStatus, detected: Bool = true) -> AgentIntegrationRow {
            AgentIntegrationRow(isDetected: detected, status: status)
        }
        XCTAssertEqual(row(.notInstalled).installTitle, "Enable")
        XCTAssertFalse(row(.notInstalled).canRemove)
        XCTAssertNil(row(.notInstalled, detected: false).installTitle)
        XCTAssertTrue(row(.installed).isOn)
        XCTAssertNil(row(.installed).installTitle)
        XCTAssertTrue(row(.installed, detected: false).canRemove, "hooks can outlive the tool")
        XCTAssertEqual(row(.outdated).installTitle, "Update")
        XCTAssertNil(row(.unreadable("x")).installTitle)
        XCTAssertFalse(row(.unreadable("x")).canRemove)
    }

    func testAgentIntegrationsAreFoundBySearch() {
        for query in ["claude code", "antigravity", "hooks"] {
            XCTAssertTrue(searchSettings(query).contains { $0.title == agentIntegrationsTitle }, query)
        }
    }
}

final class OrderedJSONTests: XCTestCase {
    func testTextSurvivesExactly() throws {
        let text = "{\n  \"b\": [\n    1e3,\n    -0.10,\n    \"\\u00e9 \\\" é\"\n  ],\n  \"a\": {},\n  \"b\": true\n}"
        let value = try OrderedJSON.parse(text)
        XCTAssertEqual(value.serialized(indent: "  "), text)
        XCTAssertEqual(value["b"], .literal("true"), "the last duplicate is the one tools act on")
    }

    func testWhatIsNotJSONIsRefused() {
        for bad in ["", "{", "[1,]", "{\"a\":1,}", "{'a':1}", "[1] x", "tru", "01", "\"\\q\"", "\"open",
                    "{\"a\" 1}", "// c\n{}", String(repeating: "[", count: 5000)] {
            XCTAssertThrowsError(try OrderedJSON.parse(bad), String(bad.prefix(20)))
        }
    }

    func testTheIndentIsTheOneInUse() {
        XCTAssertEqual(OrderedJSON.indent(of: "{\n\t\"a\": 1\n}"), "\t")
        XCTAssertEqual(OrderedJSON.indent(of: "{\n    \"a\": 1\n}"), "    ")
        XCTAssertEqual(OrderedJSON.indent(of: "{}"), "  ")
    }

    func testTheDiffShowsChangesWithTheirSurroundings() {
        XCTAssertEqual(lineDiff(from: "a\nb\nc\nd\ne", to: "a\nb\nc\nX\ne", context: 1), "…\n c\n-d\n+X\n e")
        XCTAssertEqual(lineDiff(from: "", to: "a\nb"), "+a\n+b")
        XCTAssertEqual(lineDiff(from: "a", to: "a"), "")
    }
}
