import Testing
@testable import YouxPC

@Suite("pc_do step parsing")
struct ActionSequenceTests {

    @Test("Each kind of step is read")
    func parsesSteps() throws {
        let raw: [Any] = [
            ["click": "e7"], ["type": "Ada", "into": "Name"], ["type": "x"],
            ["key": "cmd+a"], ["scroll": "Down"], ["wait": 1], ["click": 7],
        ]
        let steps = try ActionSequence.parse(raw).get()
        #expect(steps == [
            .click("e7"), .type(text: "Ada", into: "Name"), .type(text: "x", into: nil),
            .key("cmd+a"), .scroll("down"), .wait(1), .click("7"),
        ])
    }

    @Test("Malformed input is named, not guessed at")
    func rejectsBadInput() {
        #expect(ActionSequence.parse("click e7") == .failure(.notAList))
        #expect(ActionSequence.parse([Any]()) == .failure(.empty))
        #expect(ActionSequence.parse([["click": "e1"], ["press": "e2"]]) == .failure(.unreadable(2)))
        #expect(ActionSequence.parse(Array(repeating: ["click": "e1"], count: 31)) == .failure(.tooMany(31)))
    }

    @Test("Only a target written with its e is an id")
    func tellsIdsFromNames() {
        #expect(ActionSequence.target("e7").index == 7)
        #expect(ActionSequence.target("[e12]").index == 12)
        #expect(ActionSequence.target("7").index == nil)
        #expect(ActionSequence.target("7").name == "7")
        #expect(ActionSequence.target("Equals").name == "Equals")
        #expect(ActionSequence.target("e-mail").name == "e-mail")
    }
}

// MARK: - v2: validation before anything runs

@Suite("pc_do validation")
struct ActionSequenceValidationTests {

    private func failure(_ raw: [Any]) -> ActionSequence.ParseError? {
        if case let .failure(error) = ActionSequence.parse(raw) { return error }
        return nil
    }

    @Test("A step that names two actions is refused, with its position")
    func refusesAmbiguousSteps() {
        #expect(failure([["click": "e1"], ["click": "Save", "type": "x"]]) == .ambiguous(2, ["click", "type"]))
        #expect(failure([["key": "tab", "wait": 1]]) == .ambiguous(1, ["key", "wait"]))
    }

    @Test("A field that does not belong to the step is refused")
    func refusesStrayFields() {
        #expect(failure([["click": "e1", "into": "Name"]]) == .strayField(1, field: "into", action: "click"))
        #expect(failure([["type": "a", "into": "e2", "slowly": true]]) == .strayField(1, field: "slowly", action: "type"))
        #expect(failure([["scroll": "down", "amount": 3]]) == .strayField(1, field: "amount", action: "scroll"))
        // into is fine with type
        #expect(ActionSequence.parse([["type": "a", "into": "e2"]]) == .success([.type(text: "a", into: "e2")]))
    }

    @Test("Scroll directions are checked before the first step runs")
    func checksScrollDirection() {
        #expect(failure([["click": "e1"], ["scroll": "sideways"]]) == .badScroll(2, "sideways"))
        for direction in ["up", "DOWN", "left", "Right"] {
            #expect(failure([["scroll": direction]]) == nil)
        }
    }

    @Test("Key names and modifiers are checked")
    func checksKeys() {
        for good in ["return", "Tab", "escape", "esc", "space", "delete", "pagedown", "f5", "a", "7", "+", "cmd+a", "shift+tab", "cmd+shift+z", "ctrl+option+left", "shift++", "fn+f1"] {
            #expect(ActionSequence.isValidKey(good), "\(good) should be accepted")
        }
        for bad in ["cmd", "nonsense", "ctrl+nonsense", "a+b", "cmd+", "hyper+a", "f13"] {
            // "cmd+" has "+" as its key, so it is the one that stays valid; the rest are not keys.
            #expect(ActionSequence.isValidKey(bad) == (bad == "cmd+"), "\(bad)")
        }
        #expect(failure([["key": "return"], ["key": "ctrl+nonsense"]]) == .badKey(2, "ctrl+nonsense"))
    }

    @Test("Waits and typed text are bounded")
    func boundsWaitsAndText() {
        #expect(failure([["wait": -1]]) == .badWait(1))
        // Longer than the cap is allowed and cut to the cap when run, as before.
        #expect(ActionSequence.parse([["wait": 99]]) == .success([.wait(99)]))
        let long = String(repeating: "x", count: 5_001)
        #expect(failure([["click": "e1"], ["type": long]]) == .tooLong(2, 5_001))
        #expect(failure([["type": String(repeating: "x", count: 5_000)]]) == nil)
    }

    @Test("The first bad step decides the error, and every message says nothing ran")
    func messagesSayNothingRan() {
        let errors: [ActionSequence.ParseError] = [
            .ambiguous(3, ["click", "type"]), .strayField(3, field: "into", action: "click"),
            .badScroll(3, "x"), .badKey(3, "x"), .badWait(3), .tooLong(3, 9_999),
        ]
        for error in errors {
            let message = ActionSequence.message(for: error)
            #expect(message.contains("Step 3"), "\(message)")
            #expect(message.contains("Nothing was run"), "\(message)")
        }
    }

    @Test("handle() refuses an invalid batch before touching any app")
    func handleRefusesInvalidBatch() throws {
        let response = ActionSequence.handle([
            "steps": [["click": "e1"], ["scroll": "sideways"]], "app": "NoSuchApp-for-tests",
        ])
        #expect(response["isError"] as? Bool == true)
        let content = try #require((response["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(content.contains("Step 2"))
    }
}

// MARK: - v2: options

@Suite("pc_do options")
struct ActionSequenceOptionTests {

    @Test("A call that sends only steps and app behaves as before")
    func defaultsKeepV1Behaviour() throws {
        let options = try ActionSequence.parseOptions(["steps": [["click": "e1"]], "app": "Notes"]).get()
        #expect(options == ActionSequence.RunOptions(onError: .stop, timeoutSeconds: 60, dryRun: false))
    }

    @Test("Valid options are read, case and type tolerant")
    func readsOptions() throws {
        let options = try ActionSequence.parseOptions([
            "on_error": "Continue", "timeout_seconds": 90, "dry_run": true,
        ]).get()
        #expect(options == ActionSequence.RunOptions(onError: .keepGoing, timeoutSeconds: 90, dryRun: true))
        #expect(try ActionSequence.parseOptions(["dry_run": "true"]).get().dryRun)
        #expect(try ActionSequence.parseOptions(["timeout_seconds": 2.5]).get().timeoutSeconds == 2.5)
    }

    @Test("Bad options are named, not ignored")
    func rejectsBadOptions() {
        #expect(ActionSequence.parseOptions(["on_error": "retry"]) == .failure(.badOnError("retry")))
        #expect(ActionSequence.parseOptions(["on_error": 3]) == .failure(.badOnError("3")))
        #expect(ActionSequence.parseOptions(["timeout_seconds": 0]) == .failure(.badTimeout))
        #expect(ActionSequence.parseOptions(["timeout_seconds": 121]) == .failure(.badTimeout))
        #expect(ActionSequence.parseOptions(["timeout_seconds": "soon"]) == .failure(.badTimeout))
        #expect(ActionSequence.parseOptions(["dry_run": "maybe"]) == .failure(.badDryRun))
        #expect(ActionSequence.parseOptions(["dry_run": 1]) == .failure(.badDryRun))
    }

    @Test("The tool schema advertises the new options and still requires only steps")
    func schemaListsOptions() throws {
        let schema = try #require(ActionSequence.definition["inputSchema"] as? [String: Any])
        #expect(schema["required"] as? [String] == ["steps"])
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["steps", "app", "dry_run", "on_error", "timeout_seconds"])
        let onError = try #require(properties["on_error"] as? [String: Any])
        #expect(onError["enum"] as? [String] == ["stop", "continue"])
        let timeout = try #require(properties["timeout_seconds"] as? [String: Any])
        #expect(timeout["minimum"] as? Int == 1)
        #expect(timeout["maximum"] as? Int == 120)
        // Every description is filled in: agents read these.
        for (name, value) in properties {
            let description = (value as? [String: Any])?["description"] as? String
            #expect(description?.isEmpty == false, "\(name) needs a description")
        }
    }
}

// MARK: - v2: running (scripted executor, no accessibility needed)

@Suite("pc_do running")
struct ActionSequenceRunTests {

    /// Runs steps without touching the screen. `fail` holds the 1-based steps that fail;
    /// each step takes `secondsPerStep` on a fake clock.
    final class Script {
        var clock = 0.0
        var ran: [Int] = []
        let fail: Set<Int>
        let secondsPerStep: Double
        init(fail: Set<Int> = [], secondsPerStep: Double = 0) {
            self.fail = fail
            self.secondsPerStep = secondsPerStep
        }
        var executor: ActionSequence.Executor {
            ActionSequence.Executor(
                execute: { _, offset, _ in
                    self.ran.append(offset + 1)
                    self.clock += self.secondsPerStep
                    return self.fail.contains(offset + 1)
                        ? ToolResult(success: false, error: "Nothing on screen is named that")
                        : ToolResult(success: true)
                },
                now: { self.clock }
            )
        }
    }

    private let five: [ActionSequence.Step] = [.click("e1"), .click("e2"), .click("e3"), .click("e4"), .click("e5")]

    @Test("All steps run in order when nothing fails")
    func runsEverything() {
        let script = Script()
        let outcome = ActionSequence.run(five, app: "Notes", executor: script.executor)
        #expect(script.ran == [1, 2, 3, 4, 5])
        #expect(!outcome.failed)
        #expect(outcome.succeeded == 5)
        #expect(outcome.lines == (1...5).map { "\($0). click e\($0): ok" })
    }

    @Test("By default the first failure stops the call and the rest are not run")
    func stopsAtFirstFailure() {
        let script = Script(fail: [2])
        let outcome = ActionSequence.run(five, app: "Notes", executor: script.executor)
        #expect(script.ran == [1, 2])
        #expect(outcome.failed)
        #expect(outcome.failedSteps == [2])
        #expect(outcome.succeeded == 1)
        #expect(outcome.notRun == 3)
        #expect(outcome.lines[1].hasPrefix("2. click e2: FAILED."))
        #expect(outcome.lines.last == "Stopped. The remaining 3 steps were not run.")
    }

    @Test("A failure in the last step stops nothing and says nothing was skipped")
    func failureInLastStep() {
        let script = Script(fail: [5])
        let outcome = ActionSequence.run(five, app: "Notes", executor: script.executor)
        #expect(script.ran == [1, 2, 3, 4, 5])
        #expect(outcome.notRun == 0)
        #expect(!outcome.lines.contains { $0.hasPrefix("Stopped") })
        // One step left reads "was", not "were".
        let four = ActionSequence.run(five, app: "Notes", executor: Script(fail: [4]).executor)
        #expect(four.lines.last == "Stopped. The remaining 1 step was not run.")
    }

    @Test("on_error continue runs every step and reports which failed")
    func continuesAfterFailure() {
        let script = Script(fail: [2, 4])
        let outcome = ActionSequence.run(
            five, app: "Notes", options: .init(onError: .keepGoing), executor: script.executor
        )
        #expect(script.ran == [1, 2, 3, 4, 5])
        #expect(outcome.failed)
        #expect(outcome.failedSteps == [2, 4])
        #expect(outcome.succeeded == 3)
        #expect(outcome.notRun == 0)
        #expect(outcome.lines.last == "2 of 5 steps failed (steps 2, 4).")
        #expect(!outcome.lines.contains { $0.hasPrefix("Stopped") })
    }

    @Test("on_error continue with no failure adds no summary line")
    func continueModeCleanRun() {
        let outcome = ActionSequence.run(
            five, app: "Notes", options: .init(onError: .keepGoing), executor: Script().executor
        )
        #expect(!outcome.failed)
        #expect(outcome.lines.count == 5)
    }

    @Test("The time limit stops the call between steps")
    func timeLimitStopsBetweenSteps() {
        // Each step takes 10s; the limit is 25s. Steps 1, 2 and 3 start (at 0, 10, 20),
        // step 4 would start at 30 and is refused.
        let script = Script(secondsPerStep: 10)
        let outcome = ActionSequence.run(
            five, app: "Notes", options: .init(timeoutSeconds: 25), executor: script.executor
        )
        #expect(script.ran == [1, 2, 3])
        #expect(outcome.timedOut)
        #expect(outcome.failed)
        #expect(outcome.succeeded == 3)
        #expect(outcome.notRun == 2)
        #expect(outcome.lines.last == "Timed out: the 25s limit was reached before step 4. The remaining 2 steps were not run.")
    }

    @Test("A step that has started is finished even when it passes the limit")
    func startedStepIsNotCut() {
        let script = Script(secondsPerStep: 100)
        let outcome = ActionSequence.run(
            [.click("e1"), .click("e2")], app: "Notes", options: .init(timeoutSeconds: 5), executor: script.executor
        )
        #expect(script.ran == [1])
        #expect(outcome.succeeded == 1)
        #expect(outcome.notRun == 1)
        #expect(outcome.lines.last?.contains("before step 2") == true)
    }

    @Test("The time limit wins over on_error continue")
    func timeLimitBeatsContinue() {
        let script = Script(fail: [1], secondsPerStep: 30)
        let outcome = ActionSequence.run(
            five, app: "Notes", options: .init(onError: .keepGoing, timeoutSeconds: 40), executor: script.executor
        )
        #expect(script.ran == [1, 2])
        #expect(outcome.timedOut)
        #expect(outcome.failedSteps == [1])
    }

    @Test("A fast run never reports a timeout")
    func fastRunDoesNotTimeOut() {
        let script = Script(secondsPerStep: 0.5)
        let outcome = ActionSequence.run(five, app: "Notes", options: .init(timeoutSeconds: 60), executor: script.executor)
        #expect(!outcome.timedOut)
        #expect(outcome.succeeded == 5)
    }

    @Test("Hotkey validation rejects aliases that performHotkey cannot dispatch")
    func hotkeyValidationMatchesDriver() {
        // Bare keys support mapSpecialKey aliases (backspace, esc)
        #expect(ActionSequence.isValidKey("backspace"))
        #expect(ActionSequence.isValidKey("esc"))
        // Hotkeys only support SpecialKey rawValues (delete, escape) and ASCII characters
        #expect(ActionSequence.isValidKey("cmd+delete"))
        #expect(ActionSequence.isValidKey("cmd+escape"))
        #expect(ActionSequence.isValidKey("cmd+a"))
        #expect(!ActionSequence.isValidKey("cmd+backspace"))
        #expect(!ActionSequence.isValidKey("cmd+esc"))
        #expect(!ActionSequence.isValidKey("cmd+é"))
    }

    @Test("A name that matched nothing gets the hint, and a bare number a note about ids")
    func failureHints() {
        let script = Script(fail: [1])
        let outcome = ActionSequence.run([.click("Save")], app: "Notes", executor: script.executor)
        #expect(outcome.lines[0].contains("Use the exact name or the id shown in the snapshot."))
        let byId = ActionSequence.run([.click("e9")], app: "Notes", executor: Script(fail: [1]).executor)
        #expect(!byId.lines[0].contains("exact name"))
    }
}

// MARK: - v2: dry run

@Suite("pc_do dry run")
struct ActionSequenceDryRunTests {

    @Test("The plan lists every step, says nothing was done and does not echo typed text")
    func planListsSteps() {
        let steps: [ActionSequence.Step] = [
            .type(text: "hunter2-secret", into: "e3"), .click("Submit"), .key("return"), .scroll("down"), .wait(2),
        ]
        let text = ActionSequence.plan(steps, options: .init(), app: "Safari", warnings: [])
        #expect(text.contains("Dry run for Safari: nothing was done. 5 steps are valid, on_error stop, time limit 60s."))
        #expect(text.contains("1. type into e3"))
        #expect(text.contains("2. click Submit"))
        #expect(text.contains("3. key return"))
        #expect(text.contains("4. scroll down"))
        #expect(text.contains("5. wait 2.0s"))
        #expect(!text.contains("hunter2-secret"))
        #expect(!text.contains("Warnings:"))
        #expect(text.hasSuffix("Send the same call without dry_run to do it."))
    }

    @Test("Long waits and a wait budget that eats the time limit are called out")
    func planWarnsAboutWaits() {
        let text = ActionSequence.plan(
            [.wait(9), .wait(5)], options: .init(timeoutSeconds: 10), app: "Notes", warnings: ["Step 1: e7 is not in the latest snapshot."]
        )
        #expect(text.contains("1. wait 9.0s (capped at 5s)"))
        #expect(text.contains("The waits alone take 10s, which uses up the 10s limit."))
        #expect(text.contains("- Step 1: e7 is not in the latest snapshot."))
    }

    @Test("Only targets written with their e count as ids")
    func findsIdTargets() {
        let steps: [ActionSequence.Step] = [
            .click("e7"), .click("7"), .type(text: "x", into: "e12"), .type(text: "y", into: "Name"), .key("tab"),
        ]
        let found = ActionSequence.idTargets(steps)
        #expect(found.map(\.position) == [1, 3])
        #expect(found.map(\.id) == ["e7", "e12"])
    }

    @Test("handle() with dry_run answers with a plan and no error")
    func handleDryRun() throws {
        let response = ActionSequence.handle([
            "steps": [["click": "e7"], ["key": "return"]], "app": "NoSuchApp-for-tests", "dry_run": true,
            "on_error": "continue", "timeout_seconds": 30,
        ])
        #expect(response["isError"] as? Bool == false)
        let content = try #require((response["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(content.contains("Dry run for NoSuchApp-for-tests: nothing was done."))
        #expect(content.contains("on_error continue, time limit 30s"))
        #expect(content.contains("is not running"))
    }

    @Test("handle() refuses bad options before doing anything")
    func handleRefusesBadOptions() throws {
        let response = ActionSequence.handle(["steps": [["click": "e1"]], "app": "X", "on_error": "retry"])
        #expect(response["isError"] as? Bool == true)
        let content = try #require((response["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(content.contains("on_error"))
    }
}
