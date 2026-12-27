import Foundation
import Testing
@testable import XcodeMCPNativeRuntime
import XcodeMCPWire

@MainActor
struct NativeWorkspaceSelectionsTests {
    /// A headless workspace with switch actions and a replaceable native selection.
    @MainActor
    private final class Workspace {
        var scheme: String? = "App"
        /// Schemes and the containers that share each scheme's name.
        var schemes: [String: [String]] = ["App": ["App"], "Tool": ["App"]]
        var destination = "My Mac"
        var testPlan = "Unit"
        /// Paths of plans that share the active plan's name.
        var duplicatePlanPaths: [String] = []
        /// A destination that Xcode does not select, as when it is unavailable.
        var unavailableDestination: String?
        var listsFail = false
        var calls: [String] = []

        var context = NativeWorkspaceSelections.Context()

        func makeSelections(destinationTimeout: Duration = .seconds(10)) -> NativeWorkspaceSelections {
            NativeWorkspaceSelections(destinationTimeout: destinationTimeout) { _, _ in self.context }
        }

        var run: NativeWorkspaceSelections.Run {
            { tool, arguments in try self.perform(tool, arguments) }
        }

        func destinations(active: Bool = true) -> [String: JSONValue] {
            ["activeSchemeName": scheme.map(JSONValue.string) ?? .null,
             "totalDestinations": .number(.int(1)),
             "destinations": .array([.object(["displayTitle": .string(destination), "isActive": .bool(active),
                                               "isEligible": .bool(true)])]),
             "activeDestinationDisplayTitle": active ? .string(destination) : .null]
        }

        private func perform(_ tool: String, _ arguments: [String: JSONValue]) throws -> [String: JSONValue] {
            calls.append(tool)
            if listsFail, tool.hasPrefix("XcodeList") { throw NativeToolExecutionError(message: "\(tool) failed") }
            func argument(_ key: String) -> String {
                if case .string(let value)? = arguments[key] { value } else { "" }
            }
            switch tool {
            case "XcodeListSchemes":
                var activeName: String?
                let entries: [JSONValue] = schemes.sorted { $0.key < $1.key }.flatMap { name, containers in
                    containers.map { container in
                        let disambiguated = containers.count > 1 ? "\(name) (\(container))" : name
                        if disambiguated == scheme { activeName = name }
                        return .object(["name": .string(name), "disambiguatedName": .string(disambiguated),
                                        "isActive": .bool(disambiguated == scheme)])
                    }
                }
                return ["activeSchemeName": activeName.map(JSONValue.string) ?? .null, "schemes": .array(entries)]
            case "XcodeListRunDestinations":
                return destinations()
            case "XcodeListTestPlans":
                guard scheme != nil else { throw NativeToolExecutionError(message: "No scheme is active") }
                let plans: [JSONValue] = duplicatePlanPaths.isEmpty
                    ? [.object(["name": .string(testPlan), "isActive": .bool(true)])]
                    : duplicatePlanPaths.enumerated().map { offset, path in
                        .object(["name": .string(testPlan), "path": .string(path), "isActive": .bool(offset == 0)])
                    }
                return ["activeTestPlanName": .string(testPlan), "testPlans": .array(plans)]
            case "XcodeSwitchScheme":
                // Like Xcode, switching the scheme also selects that scheme's test plan.
                scheme = argument("schemeName")
                testPlan = argument("schemeName") + "Tests"
                return ["activeSchemeName": .string(argument("schemeName"))]
            case "XcodeSwitchRunDestination":
                if argument("displayTitle") != unavailableDestination { destination = argument("displayTitle") }
                return ["activeSchemeName": scheme.map(JSONValue.string) ?? .null,
                        "activeDestinationDisplayTitle": .string(destination)]
            case "XcodeSwitchTestPlan":
                if let index = duplicatePlanPaths.firstIndex(of: argument("testPlanName")) {
                    duplicatePlanPaths.swapAt(0, index)
                    return ["activeTestPlanName": .string(testPlan), "activeTestPlanPath": .string(argument("testPlanName"))]
                }
                testPlan = argument("testPlanName")
                return ["activeTestPlanName": .string(testPlan)]
            default:
                Issue.record("Unexpected action \(tool)")
                return [:]
            }
        }
    }

    @Test func aSessionsSelectionIsAppliedOnlyWhereItDiffersFromTheWorkspace() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()

        try await selections.apply(nil, in: "w1", run: workspace.run)
        let first = NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit")
        #expect(selections.cachedSelection(in: "w1") == first)
        #expect(workspace.calls == ["XcodeListSchemes", "XcodeListRunDestinations", "XcodeListTestPlans"])

        // Another session switches the scheme.
        try await selections.apply(NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "ToolTests"),
                                   in: "w1", run: workspace.run)
        #expect(selections.cachedSelection(in: "w1")
            == NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "ToolTests"))

        // The first session's next operation restores its scheme and then its test plan.
        workspace.calls = []
        try await selections.apply(first, in: "w1", run: workspace.run)
        #expect(workspace.calls.filter { $0.hasPrefix("XcodeSwitch") } == ["XcodeSwitchScheme", "XcodeSwitchTestPlan"])
        #expect(selections.cachedSelection(in: "w1") == first)

        workspace.calls = []
        try await selections.apply(first, in: "w1", run: workspace.run)
        #expect(workspace.calls.isEmpty)
    }

    @Test(arguments: [true, false])
    func aReloadCanClearDestinationsWhileSwitching(switchFails: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = NativeWorkspaceSelection(scheme: "App", destination: "My Mac (Mac Catalyst)", testPlan: "Unit")
        var switching = true
        var reloading = false
        try await selections.apply(session, in: "w1") { tool, arguments in
            if tool == "XcodeSwitchRunDestination", switching {
                switching = false
                reloading = true
                if switchFails { throw NativeToolExecutionError(message: "No eligible destinations") }
                return ["activeDestinationDisplayTitle": .string("My Mac (Mac Catalyst)")]
            }
            if tool == "XcodeListRunDestinations", reloading {
                reloading = false
                return ["totalDestinations": .number(.int(0)),
                        "activeDestinationDisplayTitle": switchFails ? .null : .string("My Mac (Mac Catalyst)")]
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(workspace.destination == "My Mac (Mac Catalyst)")
        #expect(selections.cachedSelection(in: "w1") == session)
    }

    @Test func aReplacedSchemeCanRestoreItsDefaultBeforeReadback() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = NativeWorkspaceSelection(scheme: "App", destination: "My Mac (Mac Catalyst)", testPlan: "Unit")
        try await selections.apply(session, in: "w1") { tool, arguments in
            if tool == "XcodeSwitchRunDestination", workspace.context.scheme == nil {
                workspace.context.scheme = NSObject()
                throw NativeToolExecutionError(message: "No eligible destinations")
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(workspace.destination == "My Mac (Mac Catalyst)")
        #expect(selections.cachedSelection(in: "w1") == session)
    }

    @Test(arguments: [true, false])
    func aReplacementSchemeCanResetThePlanDuringRestoration(switchFails: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let desired = NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Integration")
        try await selections.apply(desired, in: "w1") { tool, arguments in
            if tool == "XcodeSwitchTestPlan", workspace.context.scheme == nil {
                workspace.context.scheme = NSObject()
                if switchFails { throw NativeToolExecutionError(message: "No active scheme") }
                return ["activeTestPlanName": .string("Integration")]
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(workspace.testPlan == "Integration")
        #expect(selections.cachedSelection(in: "w1") == desired)
    }

    @Test func aRejectedDestinationCannotBeConfirmedByItsTitleAlone() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = NativeWorkspaceSelection(scheme: "App", destination: "My Mac (Mac Catalyst)", testPlan: "Unit")
        var rejected = false
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: session, in: "w1") { tool, arguments in
                if tool == "XcodeSwitchRunDestination" {
                    rejected = true
                    throw NativeToolExecutionError(message: "Destination unavailable")
                }
                var list = try await workspace.run(tool, arguments)
                if tool == "XcodeListRunDestinations", rejected {
                    list["activeDestinationDisplayTitle"] = .string("My Mac (Mac Catalyst)")
                }
                return list
            }
        }
        #expect(rejected)
    }

    @Test(arguments: ["XcodeListTestPlans", "XcodeSwitchTestPlan"])
    func aReloadDuringPlanSelectionRestoresTheDestinationBeforeBuilding(_ action: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = NativeWorkspaceSelection(scheme: "App", destination: "My Mac (Mac Catalyst)", testPlan: "Unit")
        workspace.destination = "My Mac (Mac Catalyst)"
        if action == "XcodeSwitchTestPlan" { workspace.testPlan = "Integration" }
        _ = try await selections.prepare(for: "BuildProject", requested: session, in: "w1") { tool, arguments in
            let output = try await workspace.run(tool, arguments)
            if tool == action, workspace.context.destination == nil {
                workspace.context.destination = NSObject()
                workspace.destination = "Any iOS Simulator Device"
            }
            return output
        }
        #expect(workspace.destination == session.destination)
        #expect(selections.cachedSelection(in: "w1") == session)
    }

    @Test(arguments: ["XcodeListSchemes", "XcodeListTestPlans", "XcodeListRunDestinations"])
    func aReloadCanInterruptASelectionRead(_ action: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var waiting = false
        let run: NativeWorkspaceSelections.Run = { tool, arguments in
            if tool == action, workspace.context.scheme == nil {
                if tool == "XcodeListRunDestinations", !waiting {
                    waiting = true
                    return ["totalDestinations": .number(.int(0))]
                }
                workspace.context.scheme = NSObject()
                workspace.scheme = "Tool"
                workspace.testPlan = "Integration"
                throw NativeToolExecutionError(message: "No scheme is active")
            }
            return try await workspace.run(tool, arguments)
        }
        if action == "XcodeListRunDestinations" {
            // Only this path has already confirmed App when the poll fails.
            await #expect(throws: NativeToolExecutionError.self) {
                _ = try await selections.selection(in: "w1", run: run)
            }
        }
        let selection = try await selections.selection(in: "w1", run: run)
        #expect(selection == NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "Integration"))
    }

    @Test func aDisappearingDestinationInvalidatesThePreviousSelection() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = try await selections.selection(in: "w1", run: workspace.run)
        workspace.context.destination = NSObject()
        workspace.destination = "Any iOS Simulator Device"
        workspace.unavailableDestination = session.destination
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "XcodeListTargets", requested: session, in: "w1", run: workspace.run)
        }
        #expect(try await selections.prepare(for: "XcodeSwitchRunDestination", requested: session, in: "w1",
                                             run: workspace.run) == false)
        #expect(workspace.destination == "Any iOS Simulator Device")
    }

    @Test(arguments: ["XcodeListRunDestinations", "XcodeListTestPlans"])
    func listsFromDifferentSchemesCannotAuthorizeABuild(_ action: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: nil, in: "w1") { name, arguments in
                var result = try await workspace.run(name, arguments)
                if name == action {
                    result[action == "XcodeListTestPlans" ? "schemeName" : "activeSchemeName"] = .string("Tool")
                }
                return result
            }
        }
        #expect(try await selections.prepare(for: "BuildProject", requested: nil, in: "w1", run: workspace.run))
    }

    @Test(arguments: ["XcodeSwitchRunDestination", "XcodeSwitchTestPlan"])
    func aRejectedFirstSwitchKeepsTheSelectionRecoveredDuringPreparation(_ action: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var firstRead = true
        let reports = try await selections.prepare(for: action, requested: nil, in: "w1") { name, arguments in
            if firstRead {
                firstRead = false
                throw NativeToolExecutionError(message: "The project is reloading")
            }
            return try await workspace.run(name, arguments)
        }
        let choice = await selections.finish(action, changesWorkspace: true, output: nil,
                                             reportsSelection: reports, in: "w1", run: workspace.run)
        try await selections.apply(NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "ToolTests"),
                                   in: "w1", run: workspace.run)
        try await selections.apply(choice, in: "w1", run: workspace.run)
        #expect(workspace.scheme == "App")
        #expect(workspace.testPlan == "Unit")
    }

    @Test func anOperationFailsWhenTheSessionsSelectionCannotBeRestored() async throws {
        let workspace = Workspace()
        workspace.unavailableDestination = "iPhone 17"
        let selections = workspace.makeSelections()
        let requested = NativeWorkspaceSelection(scheme: "App", destination: "iPhone 17", testPlan: "Unit")
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: requested, in: "w1", run: workspace.run)
        }
        // Inspecting and switching still run, so the session can choose another destination.
        #expect(try await selections.prepare(for: "XcodeSwitchRunDestination", requested: requested, in: "w1",
                                             run: workspace.run) == false)
        #expect(try await selections.prepare(for: "XcodeListRunDestinations", requested: requested, in: "w1",
                                             run: workspace.run) == false)
    }

    @Test func projectReloadsCanChangeTheActivePlanWithoutReplacingTheScheme() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = try await selections.selection(in: "w1", run: workspace.run)
        workspace.context.project = NSObject()
        workspace.testPlan = "Integration"
        try await selections.apply(session, in: "w1", run: workspace.run)
        #expect(workspace.testPlan == session.testPlan)
    }

    @Test(arguments: [true, false])
    func aSchemeSwitchWaitsForItsDefaultDestination(hasNoBuildables: Bool) async throws {
        let workspace = Workspace()
        workspace.context.hasNoBuildables = hasNoBuildables
        let selections = workspace.makeSelections()
        var remaining = 3
        let applied = await selections.finish("XcodeSwitchScheme", changesWorkspace: true,
            output: ["activeSchemeName": .string("App")], reportsSelection: true, in: "w1") { tool, arguments in
                if tool == "XcodeListRunDestinations", remaining > 0 {
                    remaining -= 1
                    return ["totalDestinations": .number(.int(0))]
                }
                return try await workspace.run(tool, arguments)
            }
        #expect(applied?.scheme == "App")
        #expect(applied?.destination == (hasNoBuildables ? nil : "My Mac"))
        #expect(workspace.calls.filter { $0 == "XcodeListTestPlans" }.count == (hasNoBuildables ? 1 : 2))
    }

    @Test(arguments: [true, false])
    func anUnresolvedDestinationCanRecoverOnlyBeforeAnotherSwitch(switchSucceeds: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .zero)
        let pending = await selections.finish("XcodeSwitchScheme", changesWorkspace: true,
            output: ["activeSchemeName": .string("App")], reportsSelection: true, in: "w1") { tool, arguments in
                if tool == "XcodeListRunDestinations" {
                    return ["totalDestinations": .number(.int(0))]
                }
                return try await workspace.run(tool, arguments)
            }
        let recorded = try #require(NativeWorkspaceSelection(json: pending?.json))
        workspace.context.destination = NSObject()
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(recorded, in: "w1") { tool, arguments in
                if tool == "XcodeListRunDestinations" {
                    return ["totalDestinations": .number(.int(0)), "activeDestinationDisplayTitle": .string("My Mac")]
                }
                return try await workspace.run(tool, arguments)
            }
        }
        selections.abandon("BuildProject", changesWorkspace: true, in: "w1")

        // The broker keeps the session's original selection when reopening.
        _ = try await selections.selection(in: "w1", run: workspace.run)
        #expect(try await selections.prepare(for: "BuildProject", requested: recorded, in: "w1", run: workspace.run))
        #expect(selections.cachedSelection(in: "w1")?.destination == "My Mac")

        workspace.destination = "Any iOS Simulator Device"
        _ = await selections.finish("XcodeSwitchRunDestination", changesWorkspace: true, output: switchSucceeds ? [:] : nil,
            reportsSelection: true, in: "w1", run: workspace.run)
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(recorded, in: "w1", run: workspace.run)
        }
    }

    @Test func aReportedSchemeDestinationCanBecomeEligibleAfterTheDeadline() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .milliseconds(50))
        let selected = await selections.finish("XcodeSwitchScheme", changesWorkspace: true, output: [
            "activeSchemeName": .string("App"), "activeDestinationDisplayTitle": .string("My Mac"),
        ], reportsSelection: true, in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(tool, arguments)
        }

        workspace.destination = "My Mac (Mac Catalyst)"
        workspace.unavailableDestination = "My Mac"
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: selected, in: "w1", run: workspace.run)
        }
        workspace.unavailableDestination = nil
        #expect(try await selections.prepare(for: "BuildProject", requested: selected, in: "w1", run: workspace.run))
        #expect(workspace.destination == "My Mac")
    }

    @Test(arguments: ["XcodeOpenWorkspace", "XcodeSwitchScheme", "XcodeSwitchTestPlan", "BuildProject"],
          [true, false])
    func discoveryFailuresKeepTheFirstObservation(tool: String, failsDuringPoll: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var reads = 0
        let run: NativeWorkspaceSelections.Run = { name, arguments in
            if name == "XcodeListRunDestinations" {
                reads += 1
                if reads == 1 { return ["destinations": .array([])] }
                if reads == (failsDuringPoll ? 2 : 3) { throw NativeToolExecutionError(message: "Could not list destinations") }
            }
            return try await workspace.run(name, arguments)
        }
        let recorded: NativeWorkspaceSelection?
        if tool == "XcodeOpenWorkspace" {
            recorded = await selections.selectionAfterChange(in: "w1", run: run)
        } else if tool == "XcodeSwitchScheme" {
            recorded = await selections.finish(tool, changesWorkspace: true, output: [
                "activeSchemeName": .string("App"), "activeTestPlanName": .string("Unit"),
            ], reportsSelection: true, in: "w1", run: run)
        } else if tool == "XcodeSwitchTestPlan" {
            _ = try await selections.selection(in: "w1", run: { name, arguments in
                if name == "XcodeListRunDestinations" { return ["destinations": .array([])] }
                return try await workspace.run(name, arguments)
            }, waitForDefault: false)
            workspace.testPlan = "Integration"
            recorded = await selections.finish(tool, changesWorkspace: true, output: [
                "schemeName": .string("App"), "activeTestPlanName": .string("Integration"),
            ], reportsSelection: true, in: "w1", run: run)
        } else {
            await #expect(throws: NativeToolExecutionError.self) {
                _ = try await selections.prepare(for: tool, requested: nil, in: "w1", run: run)
            }
            recorded = selections.pendingSelection(in: "w1")
        }
        let choice = try #require(recorded)
        #expect(try await selections.prepare(for: "BuildProject", requested: choice, in: "w1", run: workspace.run))
        #expect(selections.cachedSelection(in: "w1")?.destination == "My Mac")
        _ = await selections.finish("XcodeSwitchScheme", changesWorkspace: true, output: [:],
                                    reportsSelection: true, in: "w1", run: workspace.run)
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(choice, in: "w1", run: workspace.run)
        }
    }

    @Test(arguments: ["XcodeListSchemes", "XcodeListTargets"])
    func inspectionReportsThePendingChoiceWithoutPolling(_ tool: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var reads = 0
        let reports = try await selections.prepare(for: tool, requested: nil, in: "w1") { name, arguments in
            if name == "XcodeListRunDestinations" {
                reads += 1
                if reads > 1 { throw NativeToolExecutionError(message: "Could not list destinations") }
                return ["destinations": .array([])]
            }
            return try await workspace.run(name, arguments)
        }
        #expect(reads == 1)
        let output = tool == "XcodeListSchemes" ? try await workspace.run(tool, [:]) : [:]
        let recorded = await selections.finish(tool, changesWorkspace: false, output: output,
            reportsSelection: reports, in: "w1", run: workspace.run)
        let choice = try #require(recorded)
        try await selections.apply(choice, in: "w1", run: workspace.run)
        #expect(selections.cachedSelection(in: "w1")?.destination == "My Mac")
    }

    @Test(arguments: ["XcodeSwitchScheme", "XcodeSwitchRunDestination", "XcodeSwitchTestPlan"], [true, false])
    func aRejectedSwitchCanKeepWaitingOnlyForTheCallingSession(_ tool: String, planRemoved: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .zero)
        let loading: NativeWorkspaceSelections.Run = { name, arguments in
            if name == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(name, arguments)
        }
        let first = try await selections.selection(in: "w1", run: loading)
        if planRemoved { workspace.testPlan = "Replacement" }
        let reports = try await selections.prepare(for: tool, requested: first, in: "w1", run: loading)
        workspace.listsFail = true
        let reported = await selections.finish(tool, changesWorkspace: true, output: nil, reportsSelection: reports,
            requested: first, in: "w1", run: loading)
        workspace.listsFail = false
        workspace.testPlan = "Unit"
        let next = try #require(reported)
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(first, in: "w1", run: workspace.run)
        }
        try await selections.apply(next, in: "w1", run: workspace.run)
        #expect(selections.cachedSelection(in: "w1")?.destination == "My Mac")
    }

    @Test(arguments: ["XcodeListRunDestinations", "XcodeListTestPlans"])
    func recoveryListsOfferChoicesForTheOriginalScheme(_ tool: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let pending = try await selections.selection(in: "w1", run: { name, arguments in
            if name == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(name, arguments)
        }, waitForDefault: false)
        let other = NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "ToolTests")
        try await selections.apply(other, in: "w1", run: workspace.run)
        let reports = try await selections.prepare(for: tool, requested: pending, in: "w1", run: workspace.run)
        #expect(!reports)
        #expect(workspace.scheme == "App")
        #expect(workspace.testPlan == "Unit")
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(pending, in: "w1", run: workspace.run)
        }
        try await selections.apply(other, in: "w1", run: workspace.run)
        #expect(workspace.scheme == "Tool")
    }

    @Test func aFailedInitialReadDoesNotReportAnotherSessionsPendingSelection() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        _ = try await selections.selection(in: "w1", run: { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(tool, arguments)
        }, waitForDefault: false)
        workspace.scheme = "Tool"
        workspace.context.scheme = NSObject()
        workspace.listsFail = true
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: nil, in: "w1", run: workspace.run)
        }
        #expect(selections.cachedSelection(in: "w1") == nil)
    }

    @Test(arguments: [false, true])
    func aFailedSwitchKeepsTheSessionsResolvedDefault(planReset: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let pending = try await selections.selection(in: "w1", run: { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(tool, arguments)
        }, waitForDefault: false)
        if planReset { workspace.testPlan = "Integration" }
        let action = "XcodeSwitchRunDestination"
        let reports = try await selections.prepare(for: action, requested: pending, in: "w1", run: workspace.run)
        let selected = await selections.finish(action, changesWorkspace: true, output: nil, reportsSelection: reports,
            requested: pending, in: "w1", run: workspace.run)
        #expect(selected == NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit"))
        try await selections.apply(selected ?? pending, in: "w1", run: workspace.run)
    }

    @Test(arguments: [false, true])
    func switchingTestPlansRetainsTheSessionsDestination(replacedScheme: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        workspace.destination = "My Mac (Mac Catalyst)"
        let original = try await selections.selection(in: "w1", run: workspace.run)
        workspace.destination = "Any iOS Simulator Device"
        if replacedScheme { workspace.scheme = "Tool" }
        workspace.testPlan = replacedScheme ? "ToolTests" : "Integration"
        let applied = await selections.finish("XcodeSwitchTestPlan", changesWorkspace: true,
            output: ["activeTestPlanName": .string("Integration")], reportsSelection: true, in: "w1", run: workspace.run)
        #expect(applied?.testPlan == "Integration")
        #expect(applied?.destination == original.destination)
        _ = try await selections.prepare(for: "BuildProject", requested: applied, in: "w1", run: workspace.run)
        #expect(workspace.destination == original.destination)
        #expect(workspace.scheme == original.scheme)
        #expect(workspace.testPlan == "Integration")
    }

    @Test func choosingADestinationAfterAnotherSessionSwitchedRestoresTheOriginalScheme() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let pending = try await selections.selection(in: "w1", run: { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["totalDestinations": .number(.int(0))] }
            return try await workspace.run(tool, arguments)
        }, waitForDefault: false)
        let other = NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "ToolTests")
        try await selections.apply(other, in: "w1", run: workspace.run)
        let action = "XcodeSwitchRunDestination"
        let reports = try await selections.prepare(for: action, requested: pending, in: "w1", run: workspace.run)
        #expect(workspace.scheme == "App")
        #expect(workspace.testPlan == "Unit")
        let output = try await workspace.run(action, ["displayTitle": .string("My Mac")])
        let selected = await selections.finish(action, changesWorkspace: true, output: output,
            reportsSelection: reports, in: "w1", run: workspace.run)
        #expect(selected == NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit"))
    }

    @Test(arguments: ["XcodeSwitchRunDestination", "XcodeSwitchTestPlan"], [false, true])
    func bothInvalidChoicesCanBeRepairedInEitherOrder(_ first: String, removedDuringSwitch: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        if removedDuringSwitch {
            workspace.destination = "Old Mac"
            workspace.testPlan = "Retired"
        } else {
            workspace.unavailableDestination = "Old Mac"
        }
        let previous = NativeWorkspaceSelection(scheme: "App", destination: "Old Mac", testPlan: "Retired")
        let run: NativeWorkspaceSelections.Run = { tool, arguments in
            if tool == "XcodeSwitchTestPlan", arguments["testPlanName"] == .string("Retired") {
                throw NativeToolExecutionError(message: "No such plan")
            }
            return try await workspace.run(tool, arguments)
        }
        let second = first == "XcodeSwitchRunDestination" ? "XcodeSwitchTestPlan" : "XcodeSwitchRunDestination"
        var choice = previous
        for tool in [first, second] {
            let reports = try await selections.prepare(for: tool, requested: choice, in: "w1", run: run)
            if tool == first, removedDuringSwitch {
                workspace.context.project = NSObject()
                workspace.destination = "My Mac"
                workspace.unavailableDestination = "Old Mac"
                workspace.testPlan = "Unit"
            }
            let output = try await run(tool, tool == "XcodeSwitchRunDestination"
                ? ["displayTitle": .string("My Mac")] : ["testPlanName": .string("Unit")])
            let updated = await selections.finish(tool, changesWorkspace: true, output: output, reportsSelection: reports,
                                                  requested: choice, in: "w1", run: run)
            choice = try #require(updated)
            if tool == first {
                #expect(choice.scheme == previous.scheme)
                await #expect(throws: NativeToolExecutionError.self) {
                    _ = try await selections.prepare(for: "BuildProject", requested: choice, in: "w1", run: run)
                }
                let other = NativeWorkspaceSelection(scheme: "Tool", destination: "Other Mac", testPlan: "ToolTests")
                try await selections.apply(other, in: "w1", run: run)
            }
        }
        #expect(choice == NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit"))
        _ = try await selections.prepare(for: "BuildProject", requested: choice, in: "w1", run: run)
        #expect(workspace.scheme == "App")
    }

    @Test(arguments: ["XcodeListSchemes", "XcodeListTestPlans", "XcodeSwitchScheme"])
    func anUnavailableDestinationDoesNotDelayRecovery(_ tool: String) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .milliseconds(150))
        let choice = try await selections.selection(in: "w1", run: workspace.run)
        workspace.context.project = NSObject()
        var reads = 0
        let list: NativeWorkspaceSelections.Run = { tool, arguments in
            if tool == "XcodeListRunDestinations" {
                reads += 1
                return ["totalDestinations": .number(.int(0))]
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(try await selections.prepare(for: tool, requested: choice, in: "w1", run: list) == false)
        #expect(reads == 1)
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(choice, in: "w1", run: list)
        }
        reads = 0
        #expect(try await selections.prepare(for: tool, requested: choice, in: "w1", run: list) == false)
        #expect(reads == 1)
        try await selections.apply(choice, in: "w1", run: workspace.run)
        #expect(selections.cachedSelection(in: "w1") == choice)
    }

    @Test func thePlanListRestoresThePlanEvenWhenTheDestinationIsUnavailable() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let choice = try await selections.selection(in: "w1", run: workspace.run)
        workspace.testPlan = "Integration"
        workspace.context.project = NSObject()
        let reports = try await selections.prepare(for: "XcodeListTestPlans", requested: choice, in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(tool, arguments)
        }
        #expect(!reports)
        #expect(workspace.testPlan == "Unit")
    }

    @Test func theDestinationListWaitsForASavedDestinationAfterReload() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let choice = try await selections.selection(in: "w1", run: workspace.run)
        workspace.context.project = NSObject()
        var loading = true
        let reports = try await selections.prepare(for: "XcodeListRunDestinations", requested: choice, in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations", loading {
                loading = false
                return ["destinations": .array([])]
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(reports)
        #expect(selections.cachedSelection(in: "w1") == choice)
    }

    @Test func aLaterReloadGetsItsOwnDestinationWait() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .milliseconds(250))
        let pending = try await selections.selection(in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["totalDestinations": .number(.int(0))] }
            return try await workspace.run(tool, arguments)
        }
        try await selections.apply(pending, in: "w1", run: workspace.run)
        workspace.context.project = NSObject()
        var loading = true
        let next = try await selections.selection(in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations", loading {
                loading = false
                return ["totalDestinations": .number(.int(0))]
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(next.destination == "My Mac")
    }

    @Test(arguments: [false, true], [false, true])
    func aPlanSwitchCanOutliveDestinationDiscovery(planRemoved: Bool, schemeReplaced: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let loading: NativeWorkspaceSelections.Run = { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["totalDestinations": .number(.int(0))] }
            return try await workspace.run(tool, arguments)
        }
        var requested: NativeWorkspaceSelection?
        if planRemoved || schemeReplaced {
            requested = try await selections.selection(in: "w1", run: loading, waitForDefault: false)
            workspace.context.project = NSObject()
        }
        if planRemoved {
            workspace.testPlan = "New Default"
            let reports = try await selections.prepare(for: "XcodeListTestPlans", requested: requested, in: "w1") { name, args in
                if name == "XcodeSwitchTestPlan", args["testPlanName"] == .string("Unit") {
                    throw NativeToolExecutionError(message: "No such plan")
                }
                return try await workspace.run(name, args)
            }
            let result = try await workspace.run("XcodeListTestPlans", [:])
            let reported = await selections.finish("XcodeListTestPlans", changesWorkspace: false, output: result,
                reportsSelection: reports, requested: requested, in: "w1", run: workspace.run)
            requested = reported ?? requested
        }
        if schemeReplaced {
            workspace.scheme = "Tool"
            workspace.testPlan = "ToolTests"
            workspace.context.scheme = NSObject()
        }
        let reports = try await selections.prepare(for: "XcodeSwitchTestPlan", requested: requested, in: "w1",
                                                   run: planRemoved || schemeReplaced ? workspace.run : loading)
        workspace.testPlan = "Integration"
        let applied = await selections.finish("XcodeSwitchTestPlan", changesWorkspace: true,
            output: ["activeTestPlanName": .string("Integration")], reportsSelection: reports,
            requested: requested, in: "w1", run: workspace.run)
        #expect(applied == NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Integration"))
        #expect(try await selections.prepare(for: "BuildProject", requested: applied, in: "w1", run: workspace.run))
    }

    @Test func aCancelledStandaloneRequestDoesNotReplaceTheSessionChoice() async {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let original = NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit")
        selections.recordStandaloneSelection(original, in: "w1", opening: true)
        let operation = Task { @MainActor in
            selections.recordStandaloneSelection(.unknown, in: "w1", opening: false)
            selections.recordStandaloneSelection(.unknown, in: "w2", opening: true)
        }
        operation.cancel()
        await operation.value
        selections.recordStandaloneSelection(original, in: "w2", opening: true)
        #expect(selections.standaloneSelection(in: "w1") == original)
        #expect(selections.standaloneSelection(in: "w2") == original)
    }

    @Test(arguments: [false, true])
    func aPopulatedListConfirmsTheSessionEvenWhenTheDestinationObjectDoesNotChange(late: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .zero)
        let pending: NativeWorkspaceSelections.Run = { tool, arguments in
            if tool == "XcodeListRunDestinations" {
                return ["totalDestinations": .number(.int(0)), "activeDestinationDisplayTitle": .string("My Mac")]
            }
            return try await workspace.run(tool, arguments)
        }
        let session = try await selections.selection(in: "w1", run: pending)
        let reports = try await selections.prepare(for: "XcodeListRunDestinations", requested: session, in: "w1",
                                                   run: late ? pending : workspace.run)
        let confirmed = await selections.finish("XcodeListRunDestinations", changesWorkspace: false,
            output: workspace.destinations(),
            reportsSelection: reports, in: "w1", run: workspace.run)
        #expect(confirmed == NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit"))
    }

    @Test(arguments: [false, true])
    func theNextBuildUsesTheDestinationThatResolvedDuringListing(planRemoved: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let loading: NativeWorkspaceSelections.Run = { name, arguments in
            if name == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            if name == "XcodeSwitchTestPlan", planRemoved { throw NativeToolExecutionError(message: "No such plan") }
            return try await workspace.run(name, arguments)
        }
        let pending = try await selections.selection(in: "w1", run: loading, waitForDefault: false)
        if planRemoved { workspace.testPlan = "Other" }
        let reports = try await selections.prepare(for: "XcodeListRunDestinations", requested: pending, in: "w1", run: loading)
        let displayed = workspace.destinations()
        workspace.destination = "My Mac (Mac Catalyst)"
        let result = await selections.finish("XcodeListRunDestinations", changesWorkspace: false, output: displayed,
                                            reportsSelection: reports, requested: pending, in: "w1", run: workspace.run)
        let selected = try #require(result)
        #expect(selected.testPlan == "Unit")
        workspace.testPlan = "Unit"
        _ = try await selections.prepare(for: "BuildProject", requested: selected, in: "w1", run: workspace.run)
        #expect(workspace.destination == "My Mac")
    }

    @Test func destinationDiscoveryCanFinishAfterTheListAppears() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var loading = true
        let session = try await selections.selection(in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations", loading {
                loading = false
                return workspace.destinations(active: false)
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(session.destination == "My Mac")
    }

    @Test(arguments: [false, true])
    func aListFromAReplacementSchemeCannotRedirectTheNextSwitch(sameName: Bool) async throws {
        let workspace = Workspace()
        if sameName {
            workspace.schemes = ["App": ["Mac", "iOS"]]
            workspace.scheme = "App (iOS)"
        }
        let selections = workspace.makeSelections()
        let loading: NativeWorkspaceSelections.Run = { name, args in
            if name == "XcodeListRunDestinations" { return ["destinations": .array([])] }
            return try await workspace.run(name, args)
        }
        let pending = try await selections.selection(in: "w1", run: loading, waitForDefault: false)
        let reports = try await selections.prepare(for: "XcodeListRunDestinations", requested: pending, in: "w1", run: loading)
        workspace.context.scheme = NSObject()
        workspace.scheme = sameName ? "App (Mac)" : "Tool"
        var output = workspace.destinations()
        if sameName { output["activeSchemeName"] = .string("App") }
        let result = await selections.finish("XcodeListRunDestinations", changesWorkspace: false, output: output,
                                            reportsSelection: reports, requested: pending, in: "w1", run: workspace.run)
        _ = try await selections.prepare(for: "XcodeSwitchRunDestination", requested: result ?? pending, in: "w1", run: workspace.run)
        #expect(workspace.scheme == pending.scheme)
        #expect(workspace.testPlan == pending.testPlan)
    }

    @Test func aPendingDestinationCanSettleOnAnEmptyScheme() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .zero)
        let list: NativeWorkspaceSelections.Run = { tool, arguments in
            if tool == "XcodeListRunDestinations" { return ["totalDestinations": .number(.int(0))] }
            return try await workspace.run(tool, arguments)
        }
        let session = try await selections.selection(in: "w1", run: list)
        for tool in ["XcodeRead", "XcodeUpdate", "XcodeListTargets", "GetTargetBuildSettings", "UpdateTargetBuildSetting", "LocalizationPlanner"] {
            #expect(try await selections.prepare(for: tool, requested: session, in: "w1", run: list))
            #expect(selections.cachedSelection(in: "w1") == session)
        }
        for tool in ["BuildProject", "DeviceInteractionInstallAndRun"] {
            for selection in [nil, session] {
                await #expect(throws: NativeToolExecutionError.self) {
                    _ = try await selections.prepare(for: tool, requested: selection, in: "w1", run: list)
                }
            }
        }
        workspace.context.hasNoBuildables = true
        #expect(try await selections.prepare(for: "XcodeRead", requested: session, in: "w1", run: list))
        let empty = try #require(selections.cachedSelection(in: "w1"))
        #expect(empty == NativeWorkspaceSelection(scheme: "App", testPlan: "Unit"))
        workspace.context.hasNoBuildables = false
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: empty, in: "w1", run: list)
        }
    }

    @Test(arguments: ["XcodeSwitchRunDestination", "XcodeSwitchTestPlan"], [false, true])
    func aRecoverySwitchDoesNotAdoptAnUnrelatedScheme(_ action: String, sameName: Bool) async throws {
        let workspace = Workspace()
        if sameName {
            workspace.schemes = ["App": ["iOS", "Mac"]]
            workspace.scheme = "App (iOS)"
        }
        let selections = workspace.makeSelections()
        let reports = try await selections.prepare(for: action, requested: .unknown, in: "w1", run: workspace.run)
        workspace.scheme = sameName ? "App (Mac)" : "Tool"
        let result: [String: JSONValue] = action == "XcodeSwitchTestPlan"
            ? ["schemeName": .string("App"), "activeTestPlanName": .string("Unit")]
            : ["activeSchemeName": .string("App"), "activeDestinationDisplayTitle": .string("My Mac (Mac Catalyst)")]
        let selection = await selections.finish(action, changesWorkspace: true, output: result,
            reportsSelection: reports, in: "w1", run: workspace.run)
        #expect(selection == .unknown)
        #expect(workspace.destination == "My Mac")
    }

    @Test(arguments: ["XcodeSwitchRunDestination", "XcodeSwitchTestPlan"], [false, true])
    func aSwitchExecutedOnAnotherSchemeIsNotReplayed(_ action: String, sameName: Bool) async throws {
        let workspace = Workspace()
        if sameName {
            workspace.schemes = ["App": ["iOS", "Mac"]]
            workspace.scheme = "App (iOS)"
        }
        let selections = workspace.makeSelections()
        let reports = try await selections.prepare(for: action, requested: nil, in: "w1", run: workspace.run)
        let reported = sameName ? "App" : "Tool"
        if sameName { workspace.scheme = "App (Mac)" }
        let result: [String: JSONValue] = action == "XcodeSwitchTestPlan"
            ? ["schemeName": .string(reported), "activeTestPlanName": .string("Integration")]
            : ["activeSchemeName": .string(reported), "activeDestinationDisplayTitle": .string("My Mac (Mac Catalyst)")]
        let selected = await selections.finish(action, changesWorkspace: true, output: result,
            reportsSelection: reports, in: "w1", run: workspace.run)
        #expect(selected == .unknown)
        #expect(!workspace.calls.contains(action))
        #expect(!workspace.calls.contains("XcodeSwitchScheme"))
    }

    @Test func aListCanRevokeEligibilityWithoutReplacingTheNativeObject() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let previous = try await selections.selection(in: "w1", run: workspace.run)
        let output: [String: JSONValue] = [
            "activeSchemeName": .string("App"), "activeDestinationDisplayTitle": .string("My Mac"),
            "totalDestinations": .number(.int(1)),
            "destinations": .array([.object(["displayTitle": .string("My Mac"), "isActive": .bool(true), "isEligible": .bool(false)])]),
        ]
        let requested = await selections.finish("XcodeListRunDestinations", changesWorkspace: false,
            output: output, reportsSelection: true, in: "w1", run: workspace.run)
        #expect(requested == previous)
        workspace.destination = "Any iOS Simulator Device"
        workspace.unavailableDestination = "My Mac"
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: requested, in: "w1", run: workspace.run)
        }
    }

    @Test func aSchemeCanLoseItsBuildTargetsWhileWaitingForADefault() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections(destinationTimeout: .milliseconds(200))
        var reads = 0
        let session = try await selections.selection(in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" {
                reads += 1
                if reads == 2 {
                    workspace.context.hasNoBuildables = true
                }
                return ["totalDestinations": .number(.int(1)), "destinations": .array([])]
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(session == NativeWorkspaceSelection(scheme: "App", testPlan: "Unit"))
    }

    @Test func openingCannotReportTheSelectionOfADifferentScheme() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let initial = await selections.selectionAfterChange(in: "w1", reportedScheme: "Tool", run: workspace.run)
        #expect(initial == .unknown)
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(initial, in: "w1", run: workspace.run)
        }
    }

    @Test func aSchemeReplacedDuringDiscoveryDoesNotBecomeTheSessionsChoice() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let selected = await selections.finish("XcodeSwitchScheme", changesWorkspace: true,
            output: ["activeSchemeName": .string("App")], reportsSelection: true, in: "w1") { tool, arguments in
                if tool == "XcodeListRunDestinations", workspace.scheme == "App" {
                    workspace.scheme = "Tool"
                    return ["totalDestinations": .number(.int(0))]
                }
                return try await workspace.run(tool, arguments)
            }
        #expect(selected == .unknown)
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: selected, in: "w1", run: workspace.run)
        }
    }

    @Test(arguments: ["BuildProject", "XcodeSwitchRunDestination"], [false, true])
    func theFirstOperationCannotAdoptAReplacementWhileWaitingForADestination(tool: String, changeScheme: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var loading = true
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: tool, requested: nil, in: "w1") { name, arguments in
                if name == "XcodeListRunDestinations" {
                    if loading {
                        loading = false
                        return ["destinations": .array([])]
                    }
                    if changeScheme { workspace.scheme = "Tool" }
                    workspace.testPlan = "Replacement"
                }
                return try await workspace.run(name, arguments)
            }
        }
        let initial = try #require(selections.pendingSelection(in: "w1"))
        #expect(initial.scheme == "App")
        #expect(initial.testPlan == "Unit")
        await #expect(throws: NativeToolExecutionError.self) {
            try await selections.apply(initial, in: "w1", run: workspace.run)
        }
        workspace.scheme = "App"
        workspace.testPlan = "Unit"
        workspace.context.project = NSObject()
        try await selections.apply(initial, in: "w1", run: workspace.run)
        #expect(selections.cachedSelection(in: "w1")?.destination == "My Mac")
    }

    @Test func aSchemeSwitchCannotReplaceTheTestPlanWithOneOfTheSameName() async throws {
        let workspace = Workspace()
        workspace.duplicatePlanPaths = ["/A/Unit.xctestplan", "/B/Unit.xctestplan"]
        let selections = workspace.makeSelections()
        var reads = 0
        let result = await selections.finish("XcodeSwitchScheme", changesWorkspace: true,
            output: ["activeSchemeName": .string("App"), "activeTestPlanName": .string("Unit")],
            reportsSelection: true, in: "w1") { name, args in
                if name == "XcodeListRunDestinations" {
                    reads += 1
                    if reads == 1 { return ["destinations": .array([])] }
                    if reads == 2 { workspace.duplicatePlanPaths.reverse() }
                }
                return try await workspace.run(name, args)
            }
        #expect(result == .unknown)
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "RunAllTests", requested: result, in: "w1", run: workspace.run)
        }
    }

    @Test(arguments: [JSONValue.string("Integration"), .null, .string("Unit")])
    func reloadingTheSameSchemeCannotReplaceItsReportedChoices(plan: JSONValue) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let selected = await selections.finish("XcodeSwitchScheme", changesWorkspace: true, output: [
            "activeSchemeName": .string("App"),
            "activeDestinationDisplayTitle": .string(plan == .string("Unit") ? "My Mac (Mac Catalyst)" : "My Mac"),
            "activeTestPlanName": plan,
        ], reportsSelection: true, in: "w1", run: workspace.run)

        #expect(selected == .unknown)
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: selected, in: "w1", run: workspace.run)
        }
    }

    @Test(arguments: [false, true])
    func anExplicitDestinationDoesNotWaitForADefault(wasPending: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        var requested: NativeWorkspaceSelection?
        if wasPending {
            requested = try await selections.selection(in: "w1", run: { tool, arguments in
                if tool == "XcodeListRunDestinations" { return ["totalDestinations": .number(.int(0))] }
                return try await workspace.run(tool, arguments)
            }, waitForDefault: false)
            workspace.context.project = NSObject()
        }
        var readsDuringPreparation = 0
        let reports = try await selections.prepare(for: "XcodeSwitchRunDestination", requested: requested, in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" {
                readsDuringPreparation += 1
                if readsDuringPreparation == 1 { return workspace.destinations(active: false) }
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(readsDuringPreparation == 1)
        let expected = "My Mac (Mac Catalyst)"
        var readsBeforeSwitch = 0
        let selected = await selections.finish("XcodeSwitchRunDestination", changesWorkspace: true,
            output: ["activeSchemeName": .string("App"), "activeDestinationDisplayTitle": .string(expected)],
            reportsSelection: reports, requested: requested, in: "w1") { tool, arguments in
                if tool == "XcodeListRunDestinations", workspace.destination != expected {
                    readsBeforeSwitch += 1
                    if readsBeforeSwitch == 1 { return workspace.destinations(active: false) }
                }
                return try await workspace.run(tool, arguments)
            }
        #expect(readsBeforeSwitch == 1)
        #expect(selected?.destination == expected)
    }

    @Test(arguments: [false, true])
    func anExplicitSwitchWaitsForCandidatesBeforeRunning(hasSelection: Bool) async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let requested = hasSelection ? try await selections.selection(in: "w1", run: workspace.run) : nil
        workspace.context.project = NSObject()
        var reads = 0
        _ = try await selections.prepare(for: "XcodeSwitchRunDestination", requested: requested, in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" {
                reads += 1
                if reads == 1 { return ["totalDestinations": .number(.int(2)), "destinations": .array([])] }
                return workspace.destinations(active: false)
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(reads > 1)
    }

    @Test func aSuccessfulDestinationSwitchWaitsForTheReloadedList() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let reports = try await selections.prepare(for: "XcodeSwitchRunDestination", requested: .unknown, in: "w1", run: workspace.run)
        let expected = "My Mac (Mac Catalyst)"
        var reads = 0
        let applied = await selections.finish("XcodeSwitchRunDestination", changesWorkspace: true,
            output: ["activeSchemeName": .string("App"), "activeDestinationDisplayTitle": .string(expected)],
            reportsSelection: reports, in: "w1") { tool, arguments in
                if tool == "XcodeListRunDestinations" {
                    reads += 1
                    if reads <= 2 { return ["totalDestinations": .number(.int(2)), "destinations": .array([])] }
                    workspace.destination = expected
                }
                return try await workspace.run(tool, arguments)
            }
        #expect(!workspace.calls.contains("XcodeSwitchRunDestination"))
        #expect(applied?.destination == expected)
        #expect(try await selections.prepare(for: "BuildProject", requested: applied, in: "w1", run: workspace.run))
        #expect(workspace.destination == expected)
    }

    @Test func aSwitchIsReadBackWhenItCompletesAndForgottenWhenItDoesNot() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        _ = try await selections.selection(in: "w1", run: workspace.run)

        workspace.destination = "iPhone 17"
        let reported = await selections.finish("XcodeSwitchRunDestination", changesWorkspace: true, output: [:],
                                               reportsSelection: true, in: "w1", run: workspace.run)
        #expect(reported?.destination == "iPhone 17")

        // A switch that cannot be read back leaves the session to switch again before other operations.
        workspace.listsFail = true
        let unknown = await selections.finish("XcodeSwitchScheme", changesWorkspace: true, output: [:],
                                              reportsSelection: true, in: "w1", run: workspace.run)
        #expect(unknown == .unknown)
        workspace.listsFail = false
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: .unknown, in: "w1", run: workspace.run)
        }
        #expect(try await selections.prepare(for: "XcodeSwitchScheme", requested: .unknown, in: "w1",
                                             run: workspace.run) == false)

        // A failed switch leaves the session with the selection it started from, and because the
        // switch may have changed the workspace anyway, the selection is read again next time.
        let before = try await selections.selection(in: "w1", run: workspace.run)
        workspace.scheme = "Tool"
        #expect(await selections.finish("XcodeSwitchScheme", changesWorkspace: true, output: nil,
                                        reportsSelection: true, in: "w1", run: workspace.run) == before)
        #expect(selections.cachedSelection(in: "w1") == nil)
        _ = try await selections.selection(in: "w1", run: workspace.run)
        selections.abandon("XcodeSwitchTestPlan", changesWorkspace: true, in: "w1")
        #expect(selections.cachedSelection(in: "w1") == nil)
    }

    @Test func anActionThatChangesTheWorkspaceReadsTheSelectionAgainBeforeTheNextOperation() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        let session = NativeWorkspaceSelection(scheme: "App", destination: "My Mac", testPlan: "Unit")
        #expect(try await selections.prepare(for: "XcodeNewTarget", requested: session, in: "w1", run: workspace.run))
        // The new target's scheme becomes active, as with automatically created schemes.
        workspace.scheme = "Tool"
        let reported = await selections.finish("XcodeNewTarget", changesWorkspace: true, output: [:],
                                               reportsSelection: true, in: "w1", run: workspace.run)
        #expect(reported == session)

        workspace.calls = []
        _ = try await selections.prepare(for: "BuildProject", requested: session, in: "w1", run: workspace.run)
        #expect(workspace.calls.contains("XcodeSwitchScheme"))
        #expect(workspace.scheme == "App")

        // A query keeps what is known.
        _ = await selections.finish("XcodeRead", changesWorkspace: false, output: [:], reportsSelection: true,
                                    in: "w1", run: workspace.run)
        #expect(selections.cachedSelection(in: "w1") != nil)
    }

    @Test func aWorkspaceWithoutAnActiveSchemeCanBeUsed() async throws {
        let workspace = Workspace()
        workspace.scheme = nil
        let selections = workspace.makeSelections()
        #expect(try await selections.prepare(for: "XcodeListSchemes", requested: nil, in: "w1", run: workspace.run))
        #expect(selections.cachedSelection(in: "w1") == NativeWorkspaceSelection(destination: "My Mac"))

        workspace.context.project = NSObject()
        var reads = 0
        _ = try await selections.prepare(for: "XcodeSwitchRunDestination", requested: nil, in: "w1") { tool, arguments in
            if tool == "XcodeListRunDestinations" {
                reads += 1
                if reads == 1 { return ["destinations": .array([])] }
            }
            return try await workspace.run(tool, arguments)
        }
        #expect(reads == 1)
    }

    @Test func aSessionWithoutASchemeDoesNotRunWithAnotherSessionsScheme() async throws {
        let workspace = Workspace()
        workspace.scheme = nil
        let selections = workspace.makeSelections()
        let recorded = try await selections.selection(in: "w1", run: workspace.run)
        // Another session selects a scheme.
        try await selections.apply(NativeWorkspaceSelection(scheme: "Tool", destination: "My Mac", testPlan: "ToolTests"),
                                   in: "w1", run: workspace.run)
        await #expect(throws: NativeToolExecutionError.self) {
            _ = try await selections.prepare(for: "BuildProject", requested: recorded, in: "w1", run: workspace.run)
        }
    }

    @Test func schemesAndPlansThatShareANameAreToldApart() async throws {
        let workspace = Workspace()
        workspace.schemes = ["App": ["Mac", "iOS"]]
        workspace.scheme = "App (iOS)"
        workspace.duplicatePlanPaths = ["/A/Unit.xctestplan", "/B/Unit.xctestplan"]
        let selections = workspace.makeSelections()
        let selection = try await selections.selection(in: "w1", run: workspace.run)
        #expect(selection.scheme == "App (iOS)")
        #expect(selection.testPlan == "/A/Unit.xctestplan")
        let confirmed = await selections.finish("XcodeSwitchScheme", changesWorkspace: true,
            output: ["activeSchemeName": .string("App"), "activeTestPlanName": .string("Unit")],
            reportsSelection: true, requestedScheme: "App (iOS)", in: "w1", run: workspace.run)
        #expect(confirmed == selection)

        // A reload went back to A after Xcode switched to B.
        let selected = await selections.finish("XcodeSwitchTestPlan", changesWorkspace: true,
            output: ["activeTestPlanName": .string("Unit"), "activeTestPlanPath": .string("/B/Unit.xctestplan")],
            reportsSelection: true, in: "w1", run: workspace.run)
        #expect(selected?.testPlan == "/B/Unit.xctestplan")
        #expect(workspace.duplicatePlanPaths.first == "/B/Unit.xctestplan")

        // Another session's scheme of the same name in the other project is restored too.
        try await selections.apply(
            NativeWorkspaceSelection(scheme: "App (Mac)", destination: "My Mac", testPlan: "/A/Unit.xctestplan"),
            in: "w1", run: workspace.run)
        #expect(workspace.scheme == "App (Mac)")
        let other = await selections.finish("XcodeSwitchScheme", changesWorkspace: true,
            output: ["activeSchemeName": .string("App")], reportsSelection: true, requestedScheme: "App (iOS)",
            in: "w1", run: workspace.run)
        #expect(other == .unknown)
    }

    @Test func aClosedWorkspaceIsReadAgainWhenReopened() async throws {
        let workspace = Workspace()
        let selections = workspace.makeSelections()
        try await selections.apply(nil, in: "w1", run: workspace.run)
        selections.retain([])
        #expect(selections.cachedSelection(in: "w1") == nil)
    }
}
