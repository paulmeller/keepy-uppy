import Foundation

/// Adding Keepy Uppy's hooks to an AI coding tool's own settings file, and
/// taking them out again.
///
/// These files belong to the user and to somebody else's program, so the rules
/// are stricter than they would be for a file of ours:
///
/// - **Only entries carrying `AgentHookTool.marker` are ever removed or
///   replaced.** A hook the user wrote is not recognised by resemblance, even
///   one that calls `keepy-uppy`.
/// - **A file that cannot be understood is left alone**, and the reason given.
/// - Every change is preceded by a backup beside the original, and a change
///   that would alter nothing writes nothing.
///
/// The edit is pure (`AgentHookPatch`); `AgentHookInstaller` is the small part
/// that touches the disk, and it is handed its home directory. It launches
/// nothing and connects to nothing, which is what allows it in `Shared/`.

// MARK: - The tools

enum AgentHookTool: String, CaseIterable, Identifiable {
    case claudeCode = "claude-code"
    case codex
    case antigravity = "agy"

    var id: String { rawValue }

    /// Accepts the stable name, and what the tool's own command is called.
    init?(argument: String) {
        guard let tool = Self.allCases.first(where: {
            $0.rawValue == argument || $0.executableName == argument
        }) else { return nil }
        self = tool
    }

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex CLI"
        case .antigravity: return "Antigravity"
        }
    }

    var executableName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .antigravity: return "agy"
        }
    }

    /// One of the tool's own events, and what it means here.
    struct Binding: Equatable {
        enum Meaning: String { case active, idle, end }
        let event: String
        let matcher: String?
        let meaning: Meaning
    }

    /// `active` on every tool call as well as every prompt, because one prompt
    /// can be hours of work and the lease has to be renewed during it.
    var bindings: [Binding] {
        switch self {
        case .claudeCode:
            return [
                Binding(event: "UserPromptSubmit", matcher: nil, meaning: .active),
                Binding(event: "PreToolUse", matcher: nil, meaning: .active),
                Binding(event: "Stop", matcher: nil, meaning: .idle),
                // Only the "waiting for your input" notification. Claude Code
                // also sends one to ask permission for a tool, and nothing fires
                // when the answer is yes — so treating that as idle would let
                // the Mac sleep two minutes into the build it just approved.
                Binding(event: "Notification", matcher: "idle_prompt", meaning: .idle),
                Binding(event: "SessionEnd", matcher: nil, meaning: .end),
            ]
        case .codex:
            // No "session over" event to bind. The lease that `Stop` shortens
            // expires by itself.
            return [
                Binding(event: "UserPromptSubmit", matcher: nil, meaning: .active),
                Binding(event: "PreToolUse", matcher: nil, meaning: .active),
                Binding(event: "Stop", matcher: nil, meaning: .idle),
            ]
        case .antigravity:
            // `PreInvocation` runs before each call to the model, so it already
            // covers both the prompt and the gaps between tool calls.
            return [
                Binding(event: "PreInvocation", matcher: nil, meaning: .active),
                Binding(event: "Stop", matcher: nil, meaning: .idle),
            ]
        }
    }

    /// Where in the file the events live.
    enum Layout: Equatable {
        /// `{"hooks": {event: [{"matcher": …, "hooks": [handler]}]}}`
        case matcherGroups
        /// `{name: {event: [handler]}}`, one named group per integration.
        case namedGroup(String)
    }

    var layout: Layout {
        switch self {
        case .claudeCode, .codex: return .matcherGroups
        case .antigravity: return .namedGroup("keepy-uppy")
        }
    }

    /// A shell comment at the end of every command installed here, and the only
    /// thing that identifies one as ours.
    static let marker = "# keepy-uppy-managed"

    /// The command the tool will run.
    ///
    /// It always succeeds and never speaks. A hook's exit status and output are
    /// instructions to the tool — Claude Code adds `UserPromptSubmit` output to
    /// the conversation, and some statuses block what the user was doing — and
    /// a keep-awake helper that is missing or unhappy is no reason for either.
    /// So deleting the app leaves these inert, not broken. Antigravity's hooks
    /// answer in JSON, so there it says the empty thing.
    ///
    /// `/bin/sh -c` is spelled out so it does not matter whether the tool runs
    /// its hooks through a shell.
    func command(for meaning: Binding.Meaning, cliPath: String) -> String {
        let reply = self == .antigravity ? "echo {}; " : ""
        let script = "\(shellSingleQuoted(cliPath)) hook \(meaning.rawValue) --tool \(rawValue)"
            + " --key \(hookKeyFromStandardInput) >/dev/null 2>&1; \(reply)exit 0 \(Self.marker)"
        return "/bin/sh -c " + shellSingleQuoted(script)
    }

    /// Something to know after installing, if there is anything.
    var installNote: String? {
        switch self {
        case .codex:
            return "If Codex asks you to review or trust its new hooks, approve them — they don't run until you do."
        case .claudeCode, .antigravity:
            return nil
        }
    }
}

// MARK: - Errors

enum AgentHookError: Error, Equatable {
    case unreadable(path: String, reason: String)
    case unexpectedShape(path: String, at: String)
    case changedMeanwhile(path: String)
    case cannotWrite(path: String, reason: String)
    case cliUnavailable(path: String)
    case temporaryLocation

    var message: String {
        switch self {
        case .unreadable(let path, let reason):
            return "\(path) was left alone: \(reason)"
        case .unexpectedShape(let path, let key):
            return "\(path) was left alone: '\(key)' isn't laid out the way this tool's hooks are"
        case .changedMeanwhile(let path):
            return "\(path) changed while it was being edited, so nothing was written. Try again."
        case .cannotWrite(let path, let reason):
            return "\(path) could not be written: \(reason)"
        case .cliUnavailable(let path):
            return "there is no keepy-uppy command at \(path) for the hooks to run"
        case .temporaryLocation:
            return "macOS is running this copy of Keepy Uppy from a temporary location, which the hooks could not rely on. Move the app to /Applications and open it from there."
        }
    }
}

// MARK: - The edit

/// Pure: a document in, a document out.
enum AgentHookPatch {
    /// A shape this code does not recognise, named by the key it is under.
    struct ShapeError: Error, Equatable { let key: String }

    private struct Installed: Equatable {
        let event: String
        let matcher: String?
        let command: String
    }

    enum State: Equatable { case absent, current, outdated }

    static func state(of document: OrderedJSON, tool: AgentHookTool, cliPath: String) -> State {
        let found = installed(in: document, tool: tool)
        if found.isEmpty { return .absent }
        let wanted = tool.bindings.map {
            Installed(event: $0.event, matcher: $0.matcher,
                      command: tool.command(for: $0.meaning, cliPath: cliPath))
        }
        // Order is the file's business, but one of each is ours: a duplicate
        // would run the hook twice.
        return found.count == wanted.count && wanted.allSatisfy(found.contains) ? .current : .outdated
    }

    static func installing(into document: OrderedJSON, tool: AgentHookTool,
                           cliPath: String) throws -> OrderedJSON {
        guard document.members != nil else { throw ShapeError(key: "the top level") }
        // An up-to-date file is returned as it is. Removing and re-adding would
        // move our entries below any the user had added since.
        if state(of: document, tool: tool, cliPath: cliPath) == .current { return document }

        var result = removing(from: document, tool: tool)
        let container = containerKey(tool)
        var events = result[container] ?? .object([])
        guard events.members != nil else { throw ShapeError(key: container) }
        for binding in tool.bindings {
            guard var entries = (events[binding.event] ?? .array([])).elements else {
                throw ShapeError(key: binding.event)
            }
            entries.append(entry(for: binding, tool: tool, cliPath: cliPath))
            events[binding.event] = .array(entries)
        }
        result[container] = events
        return result
    }

    /// Takes out our handlers, and any group, event or container that removing
    /// them left empty. One that was already empty is somebody else's, and stays.
    static func removing(from document: OrderedJSON, tool: AgentHookTool) -> OrderedJSON {
        let container = containerKey(tool)
        guard var events = document[container], let members = events.members else { return document }
        var changed = false
        for member in members {
            guard let entries = member.value.elements else { continue }
            let kept = entries.compactMap(strippingOurs)
            guard kept != entries else { continue }
            changed = true
            events[member.key] = kept.isEmpty ? nil : .array(kept)
        }
        guard changed else { return document }
        var result = document
        result[container] = events.members?.isEmpty == true ? nil : events
        return result
    }

    private static func containerKey(_ tool: AgentHookTool) -> String {
        switch tool.layout {
        case .matcherGroups: return "hooks"
        case .namedGroup(let name): return name
        }
    }

    private static func isOurs(_ handler: OrderedJSON) -> Bool {
        handler["command"]?.textValue?.contains(AgentHookTool.marker) == true
    }

    /// An entry without our handlers, or `nil` if it was nothing but ours.
    private static func strippingOurs(_ entry: OrderedJSON) -> OrderedJSON? {
        if isOurs(entry) { return nil }
        guard let handlers = entry["hooks"]?.elements else { return entry }
        let kept = handlers.filter { !isOurs($0) }
        if kept.count == handlers.count { return entry }
        if kept.isEmpty { return nil }
        var result = entry
        result["hooks"] = .array(kept)
        return result
    }

    private static func installed(in document: OrderedJSON, tool: AgentHookTool) -> [Installed] {
        (document[containerKey(tool)]?.members ?? []).flatMap { member in
            (member.value.elements ?? []).flatMap { entry -> [Installed] in
                let handlers = entry["hooks"]?.elements ?? [entry]
                return handlers.filter(isOurs).map {
                    Installed(event: member.key, matcher: entry["matcher"]?.textValue,
                              command: $0["command"]?.textValue ?? "")
                }
            }
        }
    }

    private static func entry(for binding: AgentHookTool.Binding, tool: AgentHookTool,
                              cliPath: String) -> OrderedJSON {
        let handler = OrderedJSON.object([
            OrderedJSON.member("type", .text("command")),
            OrderedJSON.member("command", .text(tool.command(for: binding.meaning, cliPath: cliPath))),
            // Seconds. Comfortably more than the CLI ever takes, and a bound on
            // how long a tool could be kept waiting if that were wrong.
            OrderedJSON.member("timeout", .literal("10")),
        ])
        guard tool.layout == .matcherGroups else { return handler }
        let matcher = binding.matcher.map { [OrderedJSON.member("matcher", .text($0))] } ?? []
        return .object(matcher + [OrderedJSON.member("hooks", .array([handler]))])
    }
}

/// A unified-style diff, for `--dry-run`. Pure.
func lineDiff(from old: String, to new: String, context: Int = 3) -> String {
    func lines(_ text: String) -> [String] {
        text.isEmpty ? [] : text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }
    let oldLines = lines(old), newLines = lines(new)
    var removed = Set<Int>(), inserted = Set<Int>()
    for change in newLines.difference(from: oldLines) {
        switch change {
        case .remove(let offset, _, _): removed.insert(offset)
        case .insert(let offset, _, _): inserted.insert(offset)
        }
    }

    var rows: [(text: String, changed: Bool)] = []
    var i = 0, j = 0
    while i < oldLines.count || j < newLines.count {
        if i < oldLines.count, removed.contains(i) {
            rows.append(("-" + oldLines[i], true)); i += 1
        } else if j < newLines.count, inserted.contains(j) {
            rows.append(("+" + newLines[j], true)); j += 1
        } else {
            rows.append((" " + oldLines[i], false)); i += 1; j += 1
        }
    }

    var output: [String] = []
    var lastShown = -1
    let changes = rows.indices.filter { rows[$0].changed }
    let shown = Set(changes.flatMap { max(0, $0 - context)...min(rows.count - 1, $0 + context) })
    for index in shown.sorted() {
        if index > lastShown + 1 { output.append("…") }
        output.append(rows[index].text)
        lastShown = index
    }
    return output.joined(separator: "\n")
}

// MARK: - The file

enum AgentHookStatus: Equatable {
    case notInstalled
    case installed
    /// Ours, but from another build or another copy of the app.
    case outdated
    /// The file could not be understood, so nothing will be done to it.
    case unreadable(String)
}

/// One edit, worked out and not yet made.
struct AgentHookPlan: Equatable {
    let tool: AgentHookTool
    /// The path as the user knows it.
    let path: String
    /// `nil` when there is no file yet.
    let original: Data?
    let updated: Data

    var isChange: Bool { original != updated && !(original == nil && updated.isEmpty) }

    var preview: String {
        lineDiff(from: String(decoding: original ?? Data(), as: UTF8.self),
                 to: String(decoding: updated, as: UTF8.self))
    }
}

struct AgentHookInstaller {
    enum Action: Equatable { case install, remove }

    /// Both are passed in. The app's and the CLI's shared construction site is
    /// `forThisUser`, and it does not resolve to a real home under test.
    let home: String
    let environment: [String: String]
    /// The `keepy-uppy` the hooks will run.
    let cliPath: String

    static func forThisUser(cliPath: String) -> AgentHookInstaller {
        guard !PreferencesSuite.isRunningTests else {
            return AgentHookInstaller(
                home: (NSTemporaryDirectory() as NSString).appendingPathComponent("KeepyUppyTestHome"),
                environment: [:], cliPath: cliPath)
        }
        return AgentHookInstaller(home: NSHomeDirectory(),
                                  environment: ProcessInfo.processInfo.environment, cliPath: cliPath)
    }

    /// Honours the variable each tool itself honours for moving its settings. A
    /// hook written to the file the tool is not reading would look installed
    /// and never run.
    func configPath(_ tool: AgentHookTool) -> String {
        func directory(_ variable: String?, _ fallback: String) -> String {
            if let variable, let value = environment[variable], !value.isEmpty { return value }
            return (home as NSString).appendingPathComponent(fallback)
        }
        switch tool {
        case .claudeCode: return directory("CLAUDE_CONFIG_DIR", ".claude") + "/settings.json"
        case .codex: return directory("CODEX_HOME", ".codex") + "/hooks.json"
        case .antigravity: return directory(nil, ".gemini/config") + "/hooks.json"
        }
    }

    /// Whether the tool seems to be on this Mac.
    ///
    /// The usual install directories are checked as well as the `PATH`, because
    /// an app launched from the Finder gets a `PATH` with none of them on it.
    /// Its settings directory counts too, for installs under a version manager.
    func isDetected(_ tool: AgentHookTool) -> Bool {
        let files = FileManager.default
        let onPath = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let usual = ["/opt/homebrew/bin", "/usr/local/bin"]
            + [".local/bin", "bin", ".claude/local", ".bun/bin", ".npm-global/bin", ".volta/bin"]
                .map { (home as NSString).appendingPathComponent($0) }
        // Not the system directories when `home` is a test's: see `searchesSystem`.
        let directories = searchesSystem ? onPath + usual : onPath + usual.filter { $0.hasPrefix(home) }
        if directories.contains(where: { files.isExecutableFile(atPath: $0 + "/" + tool.executableName) }) {
            return true
        }
        return files.fileExists(atPath: (configPath(tool) as NSString).deletingLastPathComponent)
    }

    /// A test's answer must not depend on what the developer has installed.
    private var searchesSystem: Bool { !PreferencesSuite.isRunningTests }

    func status(_ tool: AgentHookTool) -> AgentHookStatus {
        do {
            guard let file = try read(tool) else { return .notInstalled }
            switch AgentHookPatch.state(of: file.document, tool: tool, cliPath: cliPath) {
            case .absent: return .notInstalled
            case .current: return .installed
            case .outdated: return .outdated
            }
        } catch let error as AgentHookError {
            return .unreadable(error.message)
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    /// Works out an edit without making it. This is all `--dry-run` does.
    func plan(_ action: Action, _ tool: AgentHookTool) throws -> AgentHookPlan {
        let path = configPath(tool)
        if action == .install {
            guard !cliPath.contains("/AppTranslocation/") else { throw AgentHookError.temporaryLocation }
            guard FileManager.default.isExecutableFile(atPath: cliPath) else {
                throw AgentHookError.cliUnavailable(path: cliPath)
            }
        }
        let file = try read(tool)
        let before = file?.document ?? .object([])
        let after: OrderedJSON
        switch action {
        case .install:
            do {
                after = try AgentHookPatch.installing(into: before, tool: tool, cliPath: cliPath)
            } catch let error as AgentHookPatch.ShapeError {
                throw AgentHookError.unexpectedShape(path: path, at: error.key)
            }
        case .remove:
            after = AgentHookPatch.removing(from: before, tool: tool)
        }
        // Compared as documents, so a file that merely is not formatted the way
        // it would be written here does not count as a change.
        guard after != before else {
            return AgentHookPlan(tool: tool, path: path, original: file?.data, updated: file?.data ?? Data())
        }
        let text = file.map { String(decoding: $0.data, as: UTF8.self) }
        let ending = text?.hasSuffix("\n") ?? true ? "\n" : ""
        let updated = after.serialized(indent: OrderedJSON.indent(of: text ?? "")) + ending
        return AgentHookPlan(tool: tool, path: path, original: file?.data, updated: Data(updated.utf8))
    }

    /// Makes the edit. Returns the backup's path, or `nil` when there was
    /// nothing to back up or nothing to do.
    @discardableResult
    func apply(_ plan: AgentHookPlan, now: Date) throws -> String? {
        guard plan.isChange else { return nil }
        let target = try resolved(plan.path)
        guard FileManager.default.contents(atPath: target) == plan.original else {
            throw AgentHookError.changedMeanwhile(path: plan.path)
        }
        do {
            try FileManager.default.createDirectory(
                atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            var backup: String?
            if plan.original != nil {
                let path = unusedBackupPath(for: target, now: now)
                try FileManager.default.copyItem(atPath: target, toPath: path)
                backup = path
            }
            try replace(target, with: plan.updated)
            return backup
        } catch {
            throw AgentHookError.cannotWrite(path: plan.path, reason: error.localizedDescription)
        }
    }

    // MARK: Disk

    private func read(_ tool: AgentHookTool) throws -> (data: Data, document: OrderedJSON)? {
        let path = configPath(tool)
        let target = try resolved(path)
        guard FileManager.default.fileExists(atPath: target) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: target))
        } catch {
            throw AgentHookError.unreadable(path: path, reason: error.localizedDescription)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw AgentHookError.unreadable(path: path, reason: "not UTF-8 text")
        }
        // An empty file is what some tools create before they have settings.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (data, .object([])) }
        do {
            return (data, try OrderedJSON.parse(text))
        } catch let error as OrderedJSON.ParseError {
            throw AgentHookError.unreadable(path: path, reason: error.message)
        }
    }

    /// Follows symlinks. Settings files are often links into a dotfiles
    /// repository, and replacing the link with a file would quietly detach it.
    private func resolved(_ path: String) throws -> String {
        if let real = realpath(path, nil) {
            defer { free(real) }
            return String(cString: real)
        }
        var info = stat()
        guard lstat(path, &info) != 0 else {
            throw AgentHookError.unreadable(path: path, reason: "it is a link to something that isn't there")
        }
        return path
    }

    private func unusedBackupPath(for path: String, now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "\(path).keepy-uppy-backup-\(formatter.string(from: now))"
        var candidate = base
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// Atomic, and keeps the file's permissions — settings can hold secrets, and
    /// a `0600` file must not come back readable by everyone.
    private func replace(_ path: String, with data: Data) throws {
        let files = FileManager.default
        let mode = (try? files.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
        let temporary = "\(path).keepy-uppy-\(UUID().uuidString)"
        guard files.createFile(atPath: temporary, contents: data,
                               attributes: [.posixPermissions: mode ?? 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary, path) == 0 else {
            let reason = errno
            try? files.removeItem(atPath: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
        }
    }
}
