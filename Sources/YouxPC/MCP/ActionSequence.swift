// ActionSequence.swift - pc_do: several actions in one call
//
// A model turn costs seconds; an accessibility press costs a fraction of one.
// In the benchmark about nine tenths of a run was the model deciding, one
// tool call at a time, so the way to make a task faster and cheaper is to let
// one decision carry several actions:
//
//   pc_do steps:[{"click":"4"},{"click":"7"},{"click":"Multiply"},
//                {"click":"1"},{"click":"9"},{"click":"Equals"}]
//
//   pc_do steps:[{"type":"Ada","into":"e14"},{"type":"ada@example.test","into":"e15"},
//                {"click":"Submit"}]
//
// Rules that keep it predictable:
//
// - Steps run in order and stop at the first one that fails. The answer says
//   which step failed and that the rest were not run.
// - A target is an id when written with its e (e7). Anything else is the
//   item's name, looked up on the screen as it is at that step, so a step can
//   name something an earlier step made appear. The step waits up to a second
//   and a half for that name to show up.
// - Every step goes through the same code as the single tools: app policy,
//   never-press list, typing refused on non-text targets, one receipt each.
// - The answer ends with what the whole sequence changed, once the screen
//   has settled.
//
// Added in v2 (all optional, a call that worked before works the same):
//
// - Every step is checked before anything runs. A step that names two
//   actions, carries a field that does not belong to it, scrolls in an
//   unknown direction, or presses a key that does not exist is refused up front
//   with its position, so a typo in step 6 no longer shows up after steps 1
//   to 5 have already acted.
// - dry_run:true answers with the plan and any ids that are not in the
//   latest snapshot, and does nothing.
// - on_error:"continue" keeps going after a failed step instead of stopping.
//   The default stays "stop".
// - timeout_seconds (1 to 120, default 60) bounds the whole call. It is
//   checked before each step, so a step that has started is never cut off.

import AppKit
import AXorcist
import Foundation

public enum ActionSequence {

    public static let toolName = "pc_do"

    private static let maxSteps = 30
    private static let maxWaitSeconds = 5.0
    private static let maxTypeLength = 5_000
    public static let defaultTimeoutSeconds = 60.0
    static let timeoutRange = 1.0...120.0
    private static let scrollDirections: Set<String> = ["up", "down", "left", "right"]
    private static let modifierNames: Set<String> = [
        "cmd", "command", "shift", "ctrl", "control", "alt", "option", "opt", "fn", "function",
    ]
    /// How long to wait for a menu to close after a choice is made in it.
    private static let menuCloseSeconds = 1.5
    /// How long a step waits for the thing it names to appear.
    private static let nameWaitSeconds = 1.5

    // MARK: - Definition

    public static let definition: [String: Any] = [
        "name": toolName,
        "description": "Do several actions in one call, in order. Use it whenever you already know the next few "
            + "steps (pressing a series of buttons, filling a form and submitting it). Every step is checked before "
            + "the first one runs. Stops at the first step that fails unless on_error is \"continue\". Answers with each "
            + "step's outcome and what changed on screen. dry_run:true shows the plan and does nothing.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "steps": [
                    "type": "array",
                    "description": "Each step is an object with one action: click, type, key, scroll or wait.",
                    "items": [
                        "type": "object",
                        "properties": [
                            "click": [
                                "type": "string",
                                "description": "Item to click: its id (e7) or its name (\"Save\"). For keys and items labelled with a digit or one character, use the name (\"7\", \"+\"), not the id.",
                            ],
                            "type": ["type": "string", "description": "Text to put in a field."],
                            "into": [
                                "type": "string",
                                "description": "With type: the field's id or name; its content is replaced. Leave out to type at the keyboard focus.",
                            ],
                            "key": ["type": "string", "description": "Key or shortcut: return, tab, escape, down, cmd+a."],
                            "scroll": ["type": "string", "description": "up, down, left, or right."],
                            "wait": ["type": "number", "description": "Seconds to pause, at most 5. Rarely needed."],
                        ] as [String: Any],
                    ] as [String: Any],
                ] as [String: Any],
                "app": ["type": "string", "description": "App name. Leave out to continue in the app last looked at."],
                "dry_run": [
                    "type": "boolean",
                    "description": "Check the steps and show the plan, including ids that are not in the latest snapshot, without doing anything (default: false).",
                ],
                "on_error": [
                    "type": "string",
                    "enum": ["stop", "continue"],
                    "description": "stop (default): the first failed step ends the call. continue: run the rest anyway, for optional steps such as dismissing a banner.",
                ],
                "timeout_seconds": [
                    "type": "number",
                    "minimum": 1,
                    "maximum": 120,
                    "description": "Limit for the whole call, default 60. Checked before each step; a step that has started is finished.",
                ],
            ] as [String: Any],
            "required": ["steps"],
        ] as [String: Any],
    ]

    // MARK: - Steps

    enum Step: Equatable {
        case click(String)
        case type(text: String, into: String?)
        case key(String)
        case scroll(String)
        case wait(Double)

        var label: String {
            switch self {
            case let .click(target): "click \(target)"
            case let .type(_, into): into.map { "type into \($0)" } ?? "type"
            case let .key(combo): "key \(combo)"
            case let .scroll(direction): "scroll \(direction)"
            case let .wait(seconds): "wait \(seconds)s"
            }
        }
    }

    enum ParseError: Error, Equatable {
        case notAList
        case empty
        case tooMany(Int)
        case unreadable(Int)
        /// A step names more than one action, for example click and type.
        case ambiguous(Int, [String])
        /// A field that does not go with the step's action (`into` without `type`, or an unknown name).
        case strayField(Int, field: String, action: String)
        case badScroll(Int, String)
        case badKey(Int, String)
        case badWait(Int)
        case tooLong(Int, Int)
    }

    /// Fields that can start a step.
    private static let actionFields = ["click", "type", "key", "scroll", "wait"]

    /// Read and check the `steps` argument. Nothing runs until every step has passed.
    /// Targets may arrive as strings or numbers.
    static func parse(_ raw: Any?) -> Result<[Step], ParseError> {
        guard let list = raw as? [Any] else { return .failure(.notAList) }
        guard !list.isEmpty else { return .failure(.empty) }
        guard list.count <= maxSteps else { return .failure(.tooMany(list.count)) }
        var steps: [Step] = []
        for (offset, item) in list.enumerated() {
            guard let fields = item as? [String: Any] else { return .failure(.unreadable(offset + 1)) }
            switch step(from: fields, position: offset + 1) {
            case let .success(step): steps.append(step)
            case let .failure(error): return .failure(error)
            }
        }
        return .success(steps)
    }

    private static func step(from fields: [String: Any], position: Int) -> Result<Step, ParseError> {
        let present = actionFields.filter { fields[$0] != nil }
        guard let action = present.first else { return .failure(.unreadable(position)) }
        if present.count > 1 { return .failure(.ambiguous(position, present)) }
        let allowed: Set<String> = action == "type" ? ["type", "into"] : [action]
        if let stray = fields.keys.sorted().first(where: { !allowed.contains($0) }) {
            return .failure(.strayField(position, field: stray, action: action))
        }

        switch action {
        case "type":
            guard let text = fields["type"] as? String else { return .failure(.unreadable(position)) }
            if text.count > maxTypeLength { return .failure(.tooLong(position, text.count)) }
            if fields["into"] != nil, string(fields["into"]) == nil { return .failure(.unreadable(position)) }
            return .success(.type(text: text, into: string(fields["into"])))
        case "click":
            guard let target = string(fields["click"]) else { return .failure(.unreadable(position)) }
            return .success(.click(target))
        case "key":
            guard let combo = string(fields["key"]) else { return .failure(.unreadable(position)) }
            guard isValidKey(combo) else { return .failure(.badKey(position, combo)) }
            return .success(.key(combo))
        case "scroll":
            guard let direction = string(fields["scroll"]) else { return .failure(.unreadable(position)) }
            guard scrollDirections.contains(direction.lowercased()) else {
                return .failure(.badScroll(position, direction))
            }
            return .success(.scroll(direction.lowercased()))
        default:
            let seconds: Double
            if let value = fields["wait"] as? Double { seconds = value }
            else if let value = fields["wait"] as? Int { seconds = Double(value) }
            else { return .failure(.unreadable(position)) }
            guard seconds.isFinite, seconds >= 0 else { return .failure(.badWait(position)) }
            return .success(.wait(seconds))
        }
    }

    /// "+" separates modifiers from the key, and is also a key: "+", "shift++".
    static func keyParts(_ combo: String) -> [String] {
        var parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if combo.hasSuffix("+") { parts.append("+") }
        return parts
    }

    /// Modifiers (cmd, shift, ctrl, alt, fn) followed by one key that exists:
    /// a single character, or a name the keyboard drivers know.
    static func isValidKey(_ combo: String) -> Bool {
        let parts = keyParts(combo)
        guard let key = parts.last, !key.isEmpty else { return false }
        guard parts.dropLast().allSatisfy({ modifierNames.contains($0) }) else { return false }
        if key.count == 1 { return key.unicodeScalars.allSatisfy(\.isASCII) }
        if parts.count > 1 {
            // Hotkeys dispatch to Actions.hotkey -> SpecialKey(rawValue:), not mapSpecialKey aliases.
            return SpecialKey(rawValue: key) != nil
        }
        return Actions.mapSpecialKey(key) != nil || SpecialKey(rawValue: key) != nil
    }

    private static func string(_ value: Any?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? Int { return String(number) }
        return nil
    }

    /// An id is written with its e: e7, [e7]. Everything else is a name, so
    /// "7" is the key labelled 7 and not the element numbered 7.
    static func target(_ raw: String) -> (index: Int?, name: String?) {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        if trimmed.range(of: "^[eE][0-9]+$", options: .regularExpression) != nil {
            return (Int(trimmed.dropFirst()), nil)
        }
        return (nil, raw)
    }

    // MARK: - Options

    enum OnError: String, Equatable {
        case stop
        case keepGoing = "continue"
    }

    struct RunOptions: Equatable {
        var onError: OnError = .stop
        var timeoutSeconds = ActionSequence.defaultTimeoutSeconds
        var dryRun = false
    }

    enum OptionError: Error, Equatable {
        case badOnError(String)
        case badTimeout
        case badDryRun
    }

    /// Read `on_error`, `timeout_seconds` and `dry_run`. Absent means the default.
    static func parseOptions(_ args: [String: Any]) -> Result<RunOptions, OptionError> {
        var options = RunOptions()
        if let raw = args["on_error"] {
            guard let text = raw as? String, let mode = OnError(rawValue: text.lowercased()) else {
                return .failure(.badOnError(String(describing: raw)))
            }
            options.onError = mode
        }
        if let raw = args["timeout_seconds"] {
            let seconds: Double? = (raw as? Double) ?? (raw as? Int).map(Double.init)
            guard let seconds, seconds.isFinite, timeoutRange.contains(seconds) else { return .failure(.badTimeout) }
            options.timeoutSeconds = seconds
        }
        if let raw = args["dry_run"] {
            switch raw {
            case let flag as Bool: options.dryRun = flag
            case let text as String where ["true", "false"].contains(text.lowercased()):
                options.dryRun = text.lowercased() == "true"
            default: return .failure(.badDryRun)
            }
        }
        return .success(options)
    }

    // MARK: - Running

    struct Outcome {
        var lines: [String] = []
        var failed = false
        /// Steps that succeeded.
        var succeeded = 0
        /// 1-based positions of steps that failed.
        var failedSteps: [Int] = []
        /// Steps never started.
        var notRun = 0
        var timedOut = false
    }

    /// What `run` needs from the outside world. The live one drives the accessibility
    /// tree; tests pass a scripted one to check stopping, continuing and the time limit.
    struct Executor {
        /// Run one step (including waiting for its target and the pause after it) and say how it went.
        var execute: (_ step: Step, _ offset: Int, _ steps: [Step]) -> ToolResult
        /// Seconds on a monotonic clock.
        var now: () -> Double
    }

    /// Run the steps against `app`. Does not report screen changes; the caller does.
    static func run(
        _ steps: [Step], app: String?, options: RunOptions = RunOptions(), executor: Executor? = nil
    ) -> Outcome {
        let executor = executor ?? liveExecutor(app: app)
        var outcome = Outcome()
        let deadline = executor.now() + options.timeoutSeconds
        for (offset, step) in steps.enumerated() {
            let left = steps.count - offset
            if executor.now() >= deadline {
                outcome.lines.append(
                    "Timed out: the \(seconds(options.timeoutSeconds))s limit was reached before step \(offset + 1). "
                        + "The remaining \(left) step\(left == 1 ? " was" : "s were") not run."
                )
                outcome.timedOut = true
                outcome.failed = true
                outcome.notRun = left
                break
            }
            let result = executor.execute(step, offset, steps)
            let number = "\(offset + 1). "
            if result.success {
                outcome.succeeded += 1
                outcome.lines.append(number + describe(step, result) + ": ok")
                continue
            }
            var line = number + step.label + ": FAILED. " + sentence(result.error ?? "The action did not work")
            // Suggestions written for single tools name tools this call cannot use mid-sequence.
            if let suggestion = result.suggestion, !suggestion.contains("pc_find"), !suggestion.contains("pc_context") {
                line += " " + sentence(suggestion)
            } else if usesName(step) {
                line += " Use the exact name or the id shown in the snapshot."
            }
            outcome.lines.append(line)
            outcome.failed = true
            outcome.failedSteps.append(offset + 1)
            if options.onError == .stop {
                let remaining = left - 1
                if remaining > 0 {
                    outcome.lines.append("Stopped. The remaining \(remaining) step\(remaining == 1 ? " was" : "s were") not run.")
                }
                outcome.notRun = remaining
                break
            }
        }
        if options.onError == .keepGoing, !outcome.failedSteps.isEmpty {
            let list = outcome.failedSteps.map(String.init).joined(separator: ", ")
            outcome.lines.append("\(outcome.failedSteps.count) of \(steps.count) steps failed (step\(outcome.failedSteps.count == 1 ? "" : "s") \(list)).")
        }
        return outcome
    }

    private static func seconds(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// The executor that does the steps on screen. It remembers whether an action has
    /// run since the screen was last read, which decides what the next step must wait for.
    static func liveExecutor(app: String?) -> Executor {
        var stale = false   // an action has run since the screen was last read
        return Executor(
            execute: { step, offset, steps in
                let started = DispatchTime.now()
                // A name has to be looked up on the screen as it is now, and what an
                // earlier step set in motion may not be there yet: wait for it.
                if stale, let name = namedTarget(step) {
                    Snapshot.waitFor(name: name, appName: app, timeout: nameWaitSeconds)
                    stale = false
                } else if stale, goesToKeyboardFocus(step) {
                    // A key lands wherever focus is when it arrives. If the step before
                    // opened a menu or moved focus, that has to have happened first:
                    // "open the dropdown, press p, press return" sent the keys before
                    // the menu existed, chose nothing, and still reported three successes.
                    Snapshot.settle(appName: app)
                    stale = false
                }
                // The last step keeps its full pause so the final report sees its effect.
                // The pause after a press is cut short only when the next step names
                // or points at its own target. A key goes wherever focus is, so what
                // this step sets in motion (a menu opening) must be given its full
                // time; "stable for a moment" cannot tell done from not yet started.
                let next = offset + 1 < steps.count ? steps[offset + 1] : nil
                Actions.betweenSequenceSteps = next.map { !goesToKeyboardFocus($0) } ?? false
                Actions.pressedMenuItem = false
                let (tool, args, result) = perform(step, app: app)
                Actions.betweenSequenceSteps = false
                // Choosing from a menu is not finished when the press returns. Wait
                // for the menu to go before the next step touches anything.
                if result.success, offset < steps.count - 1, Actions.pressedMenuItem || confirmsMenuChoice(step) {
                    Snapshot.waitForMenuToClose(appName: app, timeout: menuCloseSeconds)
                }
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
                if let tool {
                    var logged = args
                    logged["sequence_step"] = offset + 1
                    Receipts.record(
                        tool: tool, args: logged,
                        response: MCPDispatch.formatResult(result, toolName: tool), milliseconds: elapsed
                    )
                    stale = true
                }
                return result
            },
            now: { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
        )
    }

    // MARK: - Dry run

    /// Ids written with their e (e7) that the steps use, with the step they appear in.
    static func idTargets(_ steps: [Step]) -> [(position: Int, id: String)] {
        var found: [(Int, String)] = []
        for (offset, step) in steps.enumerated() {
            let raw: String? = switch step {
            case let .click(target): target
            case let .type(_, into): into
            default: nil
            }
            if let raw, let index = target(raw).index { found.append((offset + 1, "e\(index)")) }
        }
        return found
    }

    /// Plain text for a dry run. `warnings` are things the caller found out by looking at the screen.
    static func plan(_ steps: [Step], options: RunOptions, app: String, warnings: [String]) -> String {
        var lines = [
            "Dry run for \(app): nothing was done. \(steps.count) step\(steps.count == 1 ? "" : "s") are valid, "
                + "on_error \(options.onError.rawValue), time limit \(seconds(options.timeoutSeconds))s.",
        ]
        var extra = warnings
        var plannedWait = 0.0
        for (offset, step) in steps.enumerated() {
            var line = "\(offset + 1). " + step.label
            if case let .wait(value) = step {
                let used = min(value, maxWaitSeconds)
                plannedWait += used
                if value > maxWaitSeconds { line += " (capped at \(seconds(maxWaitSeconds))s)" }
            }
            lines.append(line)
        }
        if plannedWait >= options.timeoutSeconds {
            extra.append("The waits alone take \(seconds(plannedWait))s, which uses up the \(seconds(options.timeoutSeconds))s limit.")
        }
        if !extra.isEmpty {
            lines.append("Warnings:")
            lines += extra.map { "- " + $0 }
        }
        lines.append("Send the same call without dry_run to do it.")
        return lines.joined(separator: "\n")
    }

    private static func namedTarget(_ step: Step) -> String? {
        switch step {
        case let .click(raw): target(raw).name
        case let .type(_, into): into.flatMap { target($0).name }
        default: nil
        }
    }

    private static func usesName(_ step: Step) -> Bool { namedTarget(step) != nil }

    /// Keys that pick the highlighted item of an open menu, or dismiss it.
    private static func confirmsMenuChoice(_ step: Step) -> Bool {
        guard case let .key(combo) = step else { return false }
        return ["return", "enter", "space", "escape", "esc", "tab"].contains(combo.lowercased())
    }

    private static func goesToKeyboardFocus(_ step: Step) -> Bool {
        switch step {
        case .key: true
        case let .type(_, into): into == nil
        default: false
        }
    }

    /// Returns the single tool this step corresponds to (nil for a pause), the
    /// arguments as that tool would have received them, and the result.
    private static func perform(_ step: Step, app: String?) -> (String?, [String: Any], ToolResult) {
        var args: [String: Any] = [:]
        if let app { args["app"] = app }
        switch step {
        case let .click(raw):
            let (index, name) = target(raw)
            if let index { args["index"] = "e\(index)" } else { args["query"] = name }
            let result = FocusManager.withFocusRestore {
                Actions.click(
                    query: name, role: nil, domId: nil, appName: app, x: nil, y: nil, button: nil, count: nil, index: index
                )
            }
            return ("pc_click", args, withIdHint(result, raw: raw, named: name != nil))

        case let .type(text, into):
            args["text"] = text
            let (index, name) = into.map(target) ?? (nil, nil)
            if let index { args["index"] = "e\(index)" } else if let name { args["into"] = name }
            let result = FocusManager.withFocusRestore {
                Actions.typeText(text: text, into: name, domId: nil, appName: app, clear: into != nil, index: index)
            }
            return ("pc_type", args, result)

        case let .key(combo):
            let parts = keyParts(combo)
            guard let key = parts.last, !key.isEmpty else {
                return (nil, args, ToolResult(success: false, error: "'\(combo)' is not a key."))
            }
            if parts.count > 1 {
                args["keys"] = parts
                return ("pc_hotkey", args, Actions.hotkey(keys: parts, appName: app))
            }
            args["key"] = key
            return ("pc_press", args, Actions.pressKey(key: key, modifiers: nil, appName: app))

        case let .scroll(direction):
            args["direction"] = direction
            return ("pc_scroll", args, Actions.scroll(direction: direction, amount: nil, appName: app, x: nil, y: nil))

        case let .wait(seconds):
            Thread.sleep(forTimeInterval: max(0, min(seconds, maxWaitSeconds)))
            return (nil, args, ToolResult(success: true))
        }
    }

    /// A bare number that matched nothing was probably meant as an id.
    private static func withIdHint(_ result: ToolResult, raw: String, named: Bool) -> ToolResult {
        guard !result.success, named, Int(raw) != nil else { return result }
        return ToolResult(
            success: false, error: result.error,
            suggestion: "Nothing on screen is named \"\(raw)\". If you meant the id, write it as e\(raw)."
        )
    }

    /// A click by id also says what was clicked; a click by name already does.
    private static func describe(_ step: Step, _ result: ToolResult) -> String {
        guard case let .click(raw) = step, target(raw).index != nil,
              let element = result.data?["element"] as? String, !element.isEmpty
        else { return step.label }
        var shown = "\(step.label) \"\(element.replacingOccurrences(of: "\n", with: " "))\""
        if let row = result.data?["row"] as? String { shown += " in row \"\(row)\"" }
        if let earlier = result.data?["listed_as"] as? String { shown += " (listed as \"\(earlier)\" before)" }
        return shown
    }

    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.hasSuffix(".") || trimmed.hasSuffix("?") ? trimmed : trimmed + "."
    }

    static func message(for error: ParseError) -> String {
        switch error {
        case .notAList:
            "steps must be a list, for example steps:[{\"click\":\"e7\"},{\"type\":\"hello\",\"into\":\"e3\"}]."
        case .empty:
            "steps is empty. Give at least one step."
        case let .tooMany(count):
            "\(count) steps is too many for one call; the limit is \(maxSteps). Send the first part, read the result, then continue."
        case let .unreadable(position):
            "Step \(position) has no action. Each step needs one of: click, type, key, scroll, wait."
        case let .ambiguous(position, names):
            "Step \(position) names more than one action (\(names.joined(separator: ", "))). Put each action in its own step. Nothing was run."
        case let .strayField(position, field, action):
            action == "type" || field != "into"
                ? "Step \(position) has a field \"\(field)\" that does not belong with \(action). Nothing was run."
                : "Step \(position) has \"into\" without \"type\". \"into\" only goes with type. Nothing was run."
        case let .badScroll(position, direction):
            "Step \(position) scrolls \"\(direction)\". Use up, down, left or right. Nothing was run."
        case let .badKey(position, combo):
            "Step \(position) presses \"\(combo)\", which is not a key. Use a single character or a name such as return, tab, escape, space, delete, up, down, home, end, pageup, f1, optionally after modifiers: cmd+a, shift+tab. Nothing was run."
        case let .badWait(position):
            "Step \(position) waits a negative or invalid time. Give seconds from 0 to \(Int(maxWaitSeconds)). Nothing was run."
        case let .tooLong(position, length):
            "Step \(position) types \(length) characters; the limit is \(maxTypeLength) per step. Split the text over several steps. Nothing was run."
        }
    }

    static func message(for error: OptionError) -> String {
        switch error {
        case let .badOnError(value):
            "on_error is \"\(value)\". Use \"stop\" or \"continue\"."
        case .badTimeout:
            "timeout_seconds must be a number from \(Int(timeoutRange.lowerBound)) to \(Int(timeoutRange.upperBound))."
        case .badDryRun:
            "dry_run must be true or false."
        }
    }

    // MARK: - Default profile entry point

    /// pc_do for the default and full profiles: step outcomes, then the net change.
    static func handle(_ args: [String: Any]) -> [String: Any] {
        let steps: [Step]
        switch parse(args["steps"]) {
        case let .failure(error): return text(message(for: error), isError: true)
        case let .success(parsed): steps = parsed
        }
        let options: RunOptions
        switch parseOptions(args) {
        case let .failure(error): return text(message(for: error), isError: true)
        case let .success(parsed): options = parsed
        }
        let app = (args["app"] as? String) ?? Snapshot.latestAppName
        guard let app else {
            return text("Call pc_snapshot with the app name first, or pass app.", isError: true)
        }
        if let denied = AppPolicy.check(tool: "pc_click", args: ["app": app]) {
            return MCPDispatch.formatResult(denied, toolName: toolName)
        }
        if options.dryRun {
            var warnings: [String] = []
            if Perception.findApp(named: app) == nil { warnings.append("\(app) is not running.") }
            for (position, id) in idTargets(steps) {
                if case let .failed(problem) = Snapshot.resolve(index: Int(id.dropFirst()) ?? 0, appName: app) {
                    warnings.append(
                        "Step \(position): \(id) is not in the latest snapshot (\(problem.error ?? "not found")). "
                            + "Fine if an earlier step makes it appear, otherwise take a snapshot first."
                    )
                }
            }
            return text(plan(steps, options: options, app: app, warnings: warnings), isError: false)
        }
        Snapshot.beginSequence(appName: app)
        let outcome = run(steps, app: app, options: options)
        var lines = outcome.lines
        if let changes = Snapshot.endSequence(appName: app) {
            lines.append("Changes:")
            lines.append(changes)
        }
        return text(lines.joined(separator: "\n"), isError: outcome.failed)
    }

    private static func text(_ string: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": string] as [String: Any]], "isError": isError]
    }
}
