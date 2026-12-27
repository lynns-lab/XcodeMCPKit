import Foundation
import XcodeMCPWire

/// The scheme, run destination, and test plan that one MCP session uses in a headless workspace.
package struct NativeWorkspaceSelection: Equatable, Sendable {
    /// The `_meta` key of a selection in requests and results between the server and the host.
    package static let metadataKey = "com.lynnswap.xcode-mcpkit/selection"

    /// The scheme's name, with its container when several schemes share the name.
    package var scheme: String?
    package var destination: String?
    /// The test plan's name, or its path when several plans of the scheme share the name.
    package var testPlan: String?
    /// The session's selection could not be read after it opened the workspace or switched.
    package var isUnknown = false
    /// Identifies a default that Xcode was still resolving when the session opened or switched.
    fileprivate var pendingDestination: String?

    package init(scheme: String? = nil, destination: String? = nil, testPlan: String? = nil) {
        self.scheme = scheme
        self.destination = destination
        self.testPlan = testPlan
    }

    /// A selection that the session must switch again before its operations run.
    package static var unknown: Self {
        var selection = Self()
        selection.isUnknown = true
        return selection
    }

    /// Reads the selection that the server sends in a request's `_meta`.
    package init?(json: JSONValue?) {
        guard case .object(let fields)? = json else { return nil }
        self.init(scheme: Self.string(fields["scheme"]), destination: Self.string(fields["destination"]),
                  testPlan: Self.string(fields["testPlan"]))
        isUnknown = fields["unknown"] == .bool(true)
        pendingDestination = Self.string(fields["pendingDestination"])
    }

    package var json: JSONValue {
        var fields: [String: JSONValue] = [:]
        if let scheme { fields["scheme"] = .string(scheme) }
        if let destination { fields["destination"] = .string(destination) }
        if let testPlan { fields["testPlan"] = .string(testPlan) }
        if isUnknown { fields["unknown"] = .bool(true) }
        if let pendingDestination { fields["pendingDestination"] = .string(pendingDestination) }
        return .object(fields)
    }

    static func string(_ value: JSONValue?) -> String? {
        if case .string(let string)? = value { string } else { nil }
    }
}

/// Applies each session's selection to a headless workspace before the session's operations.
///
/// Xcode may replace a generated scheme or change the active destination during a
/// project reload. Reuse the last selection while both native objects are unchanged.
@MainActor
final class NativeWorkspaceSelections {
    /// Runs a native action and returns its structured output.
    typealias Run = (_ tool: String, _ arguments: [String: JSONValue]) async throws -> [String: JSONValue]

    /// Tools that inspect or change the selection.
    static let selectionTools: Set<String> = [
        "XcodeListSchemes", "XcodeListRunDestinations", "XcodeListTestPlans",
        "XcodeSwitchScheme", "XcodeSwitchRunDestination", "XcodeSwitchTestPlan",
    ]
    private static let switchTools: Set<String> = ["XcodeSwitchScheme", "XcodeSwitchRunDestination", "XcodeSwitchTestPlan"]

    private static let toolsRequiringDestination: Set<String> = [
        "BuildProject", "RunProject", "RunAllTests", "RunSomeTests", "RenderPreview", "RunCodeSnippet", "DeviceInteractionInstallAndRun",
    ]

    enum DestinationRequirement {
        case required
        case restoreSavedChoice
        case inspectOrChangeSchemeOrPlan
    }

    enum Inspection {
        case synchronizeProject
        case observeDestinations
    }

    struct Context: Equatable {
        var project: AnyObject?
        var scheme: AnyObject?
        var destination: AnyObject?
        var hasNoBuildables = false
        var nativeDestinationsEmpty = false

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.project === rhs.project && lhs.hasSameDestinations(as: rhs)
        }

        func hasSameDestinations(as other: Self) -> Bool {
            scheme === other.scheme && destination === other.destination
                && hasNoBuildables == other.hasNoBuildables && nativeDestinationsEmpty == other.nativeDestinationsEmpty
        }
    }

    private struct ActiveSelection {
        var value: NativeWorkspaceSelection
        let schemeName: String?
        let testPlanName: String?
        let context: Context
        let hasEligibleDestinations: Bool

        var awaitingDefault: Bool {
            value.scheme != nil && !context.hasNoBuildables && value.destination == nil
        }

        var awaitingCandidates: Bool {
            awaitingDefault && !hasEligibleDestinations
        }
    }

    private struct WorkspaceState {
        var active: ActiveSelection?
        // Kept only for the standalone transport. A broker supplies its own per-session choices.
        var standalone: NativeWorkspaceSelection?
        // Reads replace the cached selection. Only a switch supersedes a pending default.
        var pendingDestination: String?
        // Both default discovery and restoring a saved choice can exhaust this wait.
        var timedOut: Context?

        mutating func waitingForDestination(_ selection: NativeWorkspaceSelection) -> NativeWorkspaceSelection {
            var value = selection
            if pendingDestination == nil { pendingDestination = UUID().uuidString }
            value.pendingDestination = pendingDestination
            return value
        }

        mutating func record(_ selection: ActiveSelection) -> ActiveSelection {
            var current = selection
            // A failed poll can return the last observation to the session.
            // Mark it pending before starting the next read.
            if current.awaitingDefault { current.value = waitingForDestination(current.value) }
            // Other sessions can still present the pending id after this read.
            // A subsequent reload gets its own discovery wait.
            if !current.awaitingDefault || timedOut != current.context { timedOut = nil }
            active = current
            return current
        }
    }

    private let destinationTimeout: Duration
    private let context: @MainActor (String, Inspection) async throws -> Context
    private var states: [String: WorkspaceState] = [:]

    init(destinationTimeout: Duration = .seconds(10), context: @escaping @MainActor (String, Inspection) async throws -> Context) {
        self.destinationTimeout = destinationTimeout
        self.context = context
    }

    /// The active selection of `workspace` as last read, or `nil` before it has been read.
    func cachedSelection(in workspace: String) -> NativeWorkspaceSelection? {
        states[workspace]?.active?.value
    }

    // A pending observation can be reported on error only to the request
    // that made it. Its identifier remains valid for sessions already waiting.
    private func beginRequest(in workspace: String) {
        if states[workspace]?.active?.awaitingDefault == true { states[workspace]?.active = nil }
    }

    func pendingSelection(in workspace: String) -> NativeWorkspaceSelection? {
        guard let current = states[workspace]?.active, current.awaitingDefault else { return nil }
        return current.value
    }

    func standaloneSelection(in workspace: String) -> NativeWorkspaceSelection? {
        states[workspace]?.standalone
    }

    func recordStandaloneSelection(_ selection: NativeWorkspaceSelection, in workspace: String, opening: Bool) {
        guard !Task.isCancelled, !opening || states[workspace]?.standalone == nil else { return }
        states[workspace, default: WorkspaceState()].standalone = selection
    }

    func selectionAfterChange(in workspace: String, reportedScheme: String? = nil, run: Run) async -> NativeWorkspaceSelection {
        beginRequest(in: workspace)
        let selected: NativeWorkspaceSelection
        do { selected = try await selection(in: workspace, run: run) }
        catch {
            if !Task.isCancelled, !(error is CancellationError) {
                NativeErrorPresentation.reportBackground("Reading the workspace's selection failed: \(error)")
            }
            selected = pendingSelection(in: workspace) ?? .unknown
        }
        if let reportedScheme, reportedScheme != selected.scheme,
           reportedScheme != states[workspace]?.active?.schemeName { return .unknown }
        return selected
    }

    func selection(in workspace: String, run: Run, waitForDefault: Bool = true) async throws -> NativeWorkspaceSelection {
        // Opening a workspace or switching schemes can start resolving a new
        // default. Do not record the temporary absence as the session's choice.
        let deadline = ContinuousClock.now.advanced(by: destinationTimeout)
        let current = try await currentSelection(in: workspace, run: run, until: deadline)
        guard waitForDefault else { return current.value }
        return try await discoverDestinations(from: current, in: workspace, run: run, until: deadline, needsDefault: true)
    }

    private func discoverDestinations(from initial: ActiveSelection, in workspace: String, run: Run,
                                      until deadline: ContinuousClock.Instant, needsDefault: Bool) async throws -> NativeWorkspaceSelection {
        var current = initial
        while needsDefault ? current.awaitingDefault : current.awaitingCandidates {
            // Calls with an absolute path open the workspace each time. Once the
            // initial wait expires, check readiness without repeating that wait.
            guard states[workspace]?.timedOut != current.context, ContinuousClock.now < deadline else { break }
            try await waitForDestinations(current, in: workspace, run: run, until: deadline, needsDefault: needsDefault)
            current = try await currentSelection(in: workspace, run: run, until: deadline)
            guard current.value.scheme == initial.value.scheme, current.value.testPlan == initial.value.testPlan else {
                states[workspace]?.active = nil
                throw NativeToolExecutionError(message: "The scheme or test plan changed while Xcode was loading destinations. Switch the scheme or test plan again.")
            }
        }
        return current.value
    }

    private func waitForDestinations(_ current: ActiveSelection, in workspace: String, run: Run,
                                     until deadline: ContinuousClock.Instant, needsDefault: Bool) async throws {
        var nextList = ContinuousClock.now
        var interval = Duration.milliseconds(25)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
            // Do not reparse project configurations on each poll. The caller
            // synchronizes them before confirming any choice.
            let observed = try await context(workspace, .observeDestinations)
            if !observed.hasSameDestinations(as: current.context) { return }
            // Each full list action writes a temporary file. Check the native
            // objects promptly but back off when only the list might change.
            if !observed.nativeDestinationsEmpty, ContinuousClock.now >= nextList {
                let list: [String: JSONValue]
                do {
                    list = try await run("XcodeListRunDestinations", ["workspaceIdentifier": .string(workspace)])
                } catch let error as NativeToolExecutionError {
                    guard try await context(workspace, .synchronizeProject) != current.context else { throw error }
                    return
                }
                if needsDefault ? Self.activeDestination(in: list) != nil : Self.hasEligibleDestination(in: list) { return }
                interval = min(interval * 2, .seconds(1))
                nextList = ContinuousClock.now.advanced(by: interval)
            }
        }
        states[workspace]?.timedOut = current.context
    }

    private func currentSelection(in workspace: String, run: Run,
                                  until deadline: ContinuousClock.Instant) async throws -> ActiveSelection {
        var observed = try await context(workspace, .synchronizeProject)
        // Never reuse a pending observation for execution. Keep it for the
        // caller if a discovery poll or the subsequent full read fails.
        if let cached = states[workspace]?.active, !cached.awaitingDefault {
            if cached.context == observed { return cached }
            states[workspace]?.active = nil
        }
        repeat {
            try Task.checkCancellation()
            let result: Result<ActiveSelection, NativeToolExecutionError>
            do {
                result = .success(try await readSelection(in: workspace, context: observed, run: run))
            } catch let error as NativeToolExecutionError {
                result = .failure(error)
            }
            // A reload can invalidate either a successful read or an error
            // such as "No scheme is active" from the test plan action.
            let updated = try await context(workspace, .synchronizeProject)
            if updated != observed {
                observed = updated
                continue
            }
            return states[workspace, default: WorkspaceState()].record(try result.get())
        } while ContinuousClock.now < deadline
        throw NativeToolExecutionError(message: "Xcode kept changing the active scheme or destination. Retry when the project has finished reloading.")
    }

    private func readSelection(in workspace: String, context: Context, run: Run) async throws -> ActiveSelection {
        let arguments: [String: JSONValue] = ["workspaceIdentifier": .string(workspace)]
        let schemes = try await run("XcodeListSchemes", arguments)
        let schemeName = NativeWorkspaceSelection.string(schemes["activeSchemeName"])
        let scheme = Self.activeEntry(in: schemes, list: "schemes", identifier: "disambiguatedName", active: "activeSchemeName")
        let destinations = try await run("XcodeListRunDestinations", arguments)
        let plans = scheme == nil ? [:] : try await run("XcodeListTestPlans", arguments)
        for reported in [destinations["activeSchemeName"], plans["schemeName"]] {
            if let name = NativeWorkspaceSelection.string(reported), name != schemeName, name != scheme {
                throw NativeToolExecutionError(message: "Xcode reported settings for different schemes. Retry when the project has finished reloading.")
            }
        }
        let testPlan = Self.activeEntry(in: plans, list: "testPlans", identifier: "path", active: "activeTestPlanName")
        let value = NativeWorkspaceSelection(scheme: scheme, destination: Self.activeDestination(in: destinations), testPlan: testPlan)
        return ActiveSelection(value: value, schemeName: schemeName,
                               testPlanName: NativeWorkspaceSelection.string(plans["activeTestPlanName"]),
                               context: context, hasEligibleDestinations: Self.hasEligibleDestination(in: destinations))
    }

    /// Prepares `workspace` for `tool` with the session's `requested` selection, or with the active
    /// one when the session has none recorded yet. Returns whether the tool's result reports the
    /// session's selection.
    ///
    /// An operation fails when the session's selection cannot be restored, so it never runs with
    /// another session's selection. Tools that inspect or switch the selection still run, so the
    /// session can correct settings that Xcode no longer offers.
    func prepare(for tool: String, requested: NativeWorkspaceSelection?, in workspace: String,
                 run: Run) async throws -> Bool {
        beginRequest(in: workspace)
        guard tool != "XcodeCloseWorkspace" else { return false }
        let deadline = ContinuousClock.now.advanced(by: destinationTimeout)
        while true {
            let reports = try await applySelection(for: tool, requested: requested, in: workspace, run: run, until: deadline)
            // An explicit switch needs an eligible candidate but not a default.
            guard tool == "XcodeSwitchRunDestination", let current = states[workspace]?.active,
                  current.awaitingCandidates,
                  states[workspace]?.timedOut != current.context, ContinuousClock.now < deadline else { return reports }
            if requested == nil || requested?.isUnknown == true {
                do {
                    _ = try await discoverDestinations(from: current, in: workspace, run: run, until: deadline, needsDefault: false)
                    return reports
                } catch {
                    states[workspace]?.active = current
                    throw error
                }
            }
            try await waitForDestinations(current, in: workspace, run: run, until: deadline, needsDefault: false)
        }
    }

    private func applySelection(for tool: String, requested: NativeWorkspaceSelection?,
                                in workspace: String, run: Run, until deadline: ContinuousClock.Instant) async throws -> Bool {
        let ownsPending = requested?.pendingDestination.map { $0 == states[workspace]?.pendingDestination } ?? false
        let pendingList = requested?.pendingDestination != nil
            && (tool == "XcodeListRunDestinations" || tool == "XcodeListTestPlans")
        do {
            if pendingList, let requested {
                // After another session switches, offer choices in the original
                // scheme without accepting that session's destination.
                try await restore(requested, in: workspace, run: run, until: deadline, ignoring: [\.destination])
                return ownsPending
            }
            if tool == "XcodeSwitchRunDestination", requested?.isUnknown != true {
                if let requested {
                    try await restore(requested, in: workspace, run: run, until: deadline, ignoring: [\.destination])
                    // If discovery just finished, a rejected switch leaves the
                    // session with its resolved default.
                    return ownsPending || cachedSelection(in: workspace) == requested
                }
                _ = try await selection(in: workspace, run: run, waitForDefault: false)
            } else {
                let requirement: DestinationRequirement
                if Self.toolsRequiringDestination.contains(tool) { requirement = .required }
                else if Self.selectionTools.contains(tool), tool != "XcodeListRunDestinations" {
                    requirement = .inspectOrChangeSchemeOrPlan
                } else { requirement = .restoreSavedChoice }
                try await apply(requested, in: workspace, run: run, destination: requirement)
            }
            return true
        } catch let error where Self.selectionTools.contains(tool) && !(error is CancellationError) {
            if requested == nil, states[workspace]?.active?.awaitingDefault == true { return true }
            if requested == nil {
                // The first read may have failed during reload. A rejected
                // switch still needs to return the caller's initial choice.
                return (try? await currentSelection(in: workspace, run: run, until: deadline)) != nil
            }
            if pendingList || tool == "XcodeSwitchRunDestination" || tool == "XcodeSwitchTestPlan" {
                if let requested, !requested.isUnknown {
                    // The plan and destination may both have disappeared.
                    // Repair them independently, always in the original scheme.
                    try await restore(requested, in: workspace, run: run, until: deadline,
                                      ignoring: [\.destination, \.testPlan])
                } else {
                    states[workspace]?.active = nil
                    _ = try? await currentSelection(in: workspace, run: run, until: deadline)
                }
            }
            return false
        }
    }

    /// Updates what is known after `tool`, which `changesWorkspace` unless it only reads, completes
    /// with `output`, or `nil` when it failed. Returns the selection its result reports.
    func finish(_ tool: String, changesWorkspace: Bool, output: [String: JSONValue]?, reportsSelection: Bool,
                requested: NativeWorkspaceSelection? = nil, requestedScheme: String? = nil,
                in workspace: String, run: Run) async -> NativeWorkspaceSelection? {
        let before = states[workspace]?.active
        let applied = reportsSelection ? before?.value : nil
        // An action that changes the workspace can change the selection even when it fails.
        if tool == "XcodeCloseWorkspace", output != nil { states[workspace] = nil }
        else if changesWorkspace || Self.switchTools.contains(tool) { states[workspace]?.active = nil }
        else if let before, let output, !Self.matchesSelection(before, listedBy: tool, output: output) {
            // A list can disprove the cached choice even if the native objects survived.
            states[workspace]?.active = nil
        }
        if tool == "XcodeListRunDestinations", let original = requested ?? applied,
           let pending = original.pendingDestination, pending == states[workspace]?.pendingDestination,
           let output, let destination = Self.activeDestination(in: output) {
            // Listing another scheme's destinations does not change the caller's scheme.
            guard original.scheme == before?.value.scheme,
                  NativeWorkspaceSelection.string(output["activeSchemeName"]) == before?.schemeName else { return original }
            if original.scheme != before?.schemeName {
                // The list alone cannot distinguish containers sharing a scheme name.
                guard let current = try? await currentSelection(in: workspace, run: run, until: .now.advanced(by: destinationTimeout)),
                      current.value.scheme == original.scheme else { return original }
            }
            // The plan may need repair independently of the destination.
            return NativeWorkspaceSelection(scheme: original.scheme, destination: destination, testPlan: original.testPlan)
        }
        if Self.switchTools.contains(tool) {
            // Even a failed switch can change the workspace while a default is pending.
            let pendingBeforeSwitch = states[workspace]?.pendingDestination
            states[workspace]?.pendingDestination = nil
            let original = applied ?? (requested?.isUnknown == false ? requested : nil)
            guard let output else {
                // Only the caller keeps waiting. The next operation checks the
                // scheme and plan before accepting the resolved destination.
                guard let original, let pending = original.pendingDestination, pending == pendingBeforeSwitch else { return applied }
                return states[workspace]?.waitingForDestination(original)
            }
            // Verify the field that changed. The other choice may disappear
            // during the switch, so retain it for the next operation to restore.
            // A reload can change the scheme after preparation but before Xcode executes the action.
            if tool != "XcodeSwitchScheme",
               let name = NativeWorkspaceSelection.string(output[tool == "XcodeSwitchTestPlan" ? "schemeName" : "activeSchemeName"]),
               name != before?.schemeName { return .unknown }
            // A session whose switch cannot be confirmed must switch again, so that it neither
            // restores what it had before nor runs with another session's selection.
            do {
                let deadline = ContinuousClock.now.advanced(by: destinationTimeout)
                if tool != "XcodeSwitchScheme", let before, before.value.scheme != before.schemeName {
                    // A short name alone cannot prove which container received the action.
                    let current = try await currentSelection(in: workspace, run: run, until: deadline)
                    guard current.value.scheme == before.value.scheme else { return .unknown }
                }
                if tool == "XcodeSwitchRunDestination",
                   let destination = NativeWorkspaceSelection.string(output["activeDestinationDisplayTitle"]) {
                    // The explicit choice needs the list, not Xcode's default.
                    var selected: NativeWorkspaceSelection
                    if let original {
                        selected = original
                    } else {
                        let current = try await currentSelection(in: workspace, run: run, until: deadline)
                        guard let scheme = before?.value.scheme, current.value.scheme == scheme,
                              NativeWorkspaceSelection.string(output["activeSchemeName"]) == current.schemeName else { return .unknown }
                        selected = current.value
                    }
                    selected.destination = destination
                    selected.pendingDestination = nil
                    try await restore(selected, in: workspace, run: run, until: deadline, ignoring: [\.testPlan])
                    return selected
                }
                if tool == "XcodeSwitchTestPlan",
                   let plan = NativeWorkspaceSelection.string(output["activeTestPlanPath"])
                    ?? NativeWorkspaceSelection.string(output["activeTestPlanName"]) {
                    // Only a still-current observation may adopt the default that
                    // appeared during this switch. An intervening client must not
                    // supply the destination merely by selecting the same scheme.
                    if var previous = original,
                       previous.pendingDestination == nil || previous.pendingDestination != pendingBeforeSwitch {
                        previous.testPlan = plan
                        try await restore(previous, in: workspace, run: run, until: deadline, ignoring: [\.destination])
                        return previous
                    }
                    let selected = await selectionAfterChange(in: workspace,
                        reportedScheme: NativeWorkspaceSelection.string(output["schemeName"]), run: run)
                    guard let scheme = before?.value.scheme, selected.scheme == scheme, selected.testPlan == plan else { return .unknown }
                    return selected
                }
                let name = NativeWorkspaceSelection.string(output["activeSchemeName"])
                let selected = await selectionAfterChange(in: workspace, reportedScheme: name, run: run)
                if tool == "XcodeSwitchScheme" {
                    // A reload can replace the scheme with one of the same name
                    // but different defaults. The switch reports unqualified names.
                    let active = states[workspace]?.active
                    if let scheme = requestedScheme ?? name, scheme != selected.scheme { return .unknown }
                    if let plan = output["activeTestPlanName"],
                       NativeWorkspaceSelection.string(plan) != active?.testPlanName { return .unknown }
                    if let destination = NativeWorkspaceSelection.string(output["activeDestinationDisplayTitle"]),
                       destination != selected.destination {
                        // A reload may have started after Xcode reported the destination.
                        // Keep that choice for restore() to verify before the next operation.
                        guard selected.pendingDestination != nil else { return .unknown }
                        return NativeWorkspaceSelection(scheme: selected.scheme, destination: destination, testPlan: selected.testPlan)
                    }
                }
                return selected
            } catch { return .unknown }
        }
        return tool == "XcodeCloseWorkspace" ? nil : applied
    }

    /// Updates what is known after `tool` ended without a result, such as when it was cancelled.
    func abandon(_ tool: String, changesWorkspace: Bool, in workspace: String) {
        if Self.switchTools.contains(tool) { states[workspace]?.pendingDestination = nil }
        if changesWorkspace || Self.switchTools.contains(tool) || tool == "XcodeCloseWorkspace" {
            states[workspace]?.active = nil
        }
    }

    /// Forgets the selections of workspaces other than `workspaces`, whose models are closed.
    func retain(_ workspaces: Set<String>) {
        states = states.filter { workspaces.contains($0.key) }
    }

    /// Makes `requested` active in `workspace`, and fails when Xcode selects something else. A part
    /// that `requested` lacks must be absent, since a switch cannot clear it. Without `requested`,
    /// the active selection is only read. The user can inspect and repair a workspace
    /// with no default destination, but cannot start a build with a pending choice.
    func apply(_ requested: NativeWorkspaceSelection?, in workspace: String, run: Run,
               destination: DestinationRequirement = .required) async throws {
        if let requested, requested.pendingDestination == nil {
            if requested.isUnknown {
                throw NativeToolExecutionError(message: "This session's scheme, run destination, and test plan could not "
                    + "be read. Switch them with XcodeSwitchScheme, XcodeSwitchRunDestination, or XcodeSwitchTestPlan "
                    + "before retrying.")
            }
            try await restore(requested, in: workspace, run: run, until: .now.advanced(by: destinationTimeout),
                              waitForCandidates: destination != .inspectOrChangeSchemeOrPlan)
        } else {
            // A later switch invalidates the pending observation. Never adopt another
            // session's choice just because the scheme names are the same.
            if let pending = requested?.pendingDestination, states[workspace]?.pendingDestination != pending {
                throw NativeToolExecutionError(message: "The workspace changed before Xcode selected a destination. Choose one with XcodeSwitchRunDestination.")
            }
            let deadline = ContinuousClock.now.advanced(by: destinationTimeout)
            let initial = try await currentSelection(in: workspace, run: run, until: deadline)
            do {
                let resolved = destination == .required
                    ? try await discoverDestinations(from: initial, in: workspace, run: run, until: deadline, needsDefault: true)
                    : initial.value
                if let requested, resolved.scheme != requested.scheme || resolved.testPlan != requested.testPlan {
                    throw NativeToolExecutionError(message: "The scheme or test plan changed while Xcode was loading destinations. Switch the scheme or test plan again.")
                }
            } catch {
                if requested == nil { states[workspace]?.active = initial }
                throw error
            }
        }
        if destination == .required, states[workspace]?.active?.awaitingDefault == true {
            throw NativeToolExecutionError(message: "Xcode could not confirm this session's destination. Retry or choose one with XcodeSwitchRunDestination.")
        }
    }

    private func restore(_ requested: NativeWorkspaceSelection, in workspace: String, run: Run,
                         until deadline: ContinuousClock.Instant, waitForCandidates: Bool = true,
                         ignoring: [WritableKeyPath<NativeWorkspaceSelection, String?>] = []) async throws {
        typealias Step = (part: WritableKeyPath<NativeWorkspaceSelection, String?>, tool: String, argument: String, kind: String)
        let scheme: Step = (\.scheme, "XcodeSwitchScheme", "schemeName", "scheme")
        let runDestination: Step = (\.destination, "XcodeSwitchRunDestination", "displayTitle", "run destination")
        let plan: Step = (\.testPlan, "XcodeSwitchTestPlan", "testPlanName", "test plan")
        // A session inspecting plans must see its own plan even when the saved
        // destination has disappeared. A destination query needs the reverse.
        let steps = waitForCandidates ? [scheme, runDestination, plan] : [scheme, plan, runDestination]
        do {
            var current = try await currentSelection(in: workspace, run: run, until: deadline)
            // Reloading while switching a test plan can reset the scheme or destination.
            // Always restore the first mismatch in the latest complete selection.
            while let step = steps.first(where: { step in
                !ignoring.contains(step.part) && current.value[keyPath: step.part] != requested[keyPath: step.part]
            }) {
                try Task.checkCancellation()
                guard let value = requested[keyPath: step.part] else {
                    throw NativeToolExecutionError(message: "This session has no \(step.kind) selected, but the "
                        + "workspace now has '\(current.value[keyPath: step.part] ?? "none")'. Switch the \(step.kind) before retrying.")
                }
                guard ContinuousClock.now < deadline else {
                    throw NativeToolExecutionError(message: "Xcode could not restore the \(step.kind) '\(value)' while reloading. "
                        + "Switch the \(step.kind) again before retrying.")
                }
                let destination = step.part == \.destination
                let previous = current
                var failure: NativeToolExecutionError?
                if destination && previous.awaitingCandidates {
                    guard waitForCandidates, states[workspace]?.timedOut != previous.context else {
                        throw NativeToolExecutionError(message: "No destinations are available for the current scheme. Retry or choose another scheme with XcodeSwitchScheme.")
                    }
                    try await waitForDestinations(previous, in: workspace, run: run, until: deadline, needsDefault: false)
                } else {
                    // Restoring the waiting session's own scheme or plan is
                    // part of its request. Only a competing choice supersedes it.
                    if requested.pendingDestination != states[workspace]?.pendingDestination {
                        states[workspace]?.pendingDestination = nil
                    }
                    do {
                        _ = try await run(step.tool, ["workspaceIdentifier": .string(workspace), step.argument: .string(value)])
                    } catch let error as NativeToolExecutionError {
                        // A replacement scheme can invalidate a plan or a
                        // destination while Xcode is applying it.
                        failure = error
                    }
                }
                states[workspace]?.active = nil
                current = try await currentSelection(in: workspace, run: run, until: deadline)
                if current.value[keyPath: step.part] == value { continue }
                if previous.context.scheme !== current.context.scheme || previous.context.project !== current.context.project { continue }
                if destination, previous.awaitingCandidates || current.awaitingCandidates { continue }
                if let failure { throw failure }
                throw NativeToolExecutionError(message: "This session's \(step.kind) '\(value)' could not be "
                    + "selected; Xcode selected \(current.value[keyPath: step.part].map { "'\($0)'" } ?? "none"). "
                    + "Switch the \(step.kind) again before retrying.")
            }
        } catch {
            // A switch that failed partway leaves the selection unknown.
            states[workspace]?.active = nil
            throw error
        }
    }

    private static func matchesSelection(_ selection: ActiveSelection, listedBy tool: String, output: [String: JSONValue]) -> Bool {
        switch tool {
        case "XcodeListRunDestinations":
            return NativeWorkspaceSelection.string(output["activeSchemeName"]) == selection.schemeName
                && activeDestination(in: output) == selection.value.destination
        case "XcodeListSchemes":
            return activeEntry(in: output, list: "schemes", identifier: "disambiguatedName", active: "activeSchemeName") == selection.value.scheme
        case "XcodeListTestPlans":
            return NativeWorkspaceSelection.string(output["schemeName"]) == selection.schemeName
                && activeEntry(in: output, list: "testPlans", identifier: "path", active: "activeTestPlanName") == selection.value.testPlan
        default:
            return true
        }
    }

    // Xcode counts incompatible destinations in totalDestinations even when it filters them out.
    private static func hasEligibleDestination(in output: [String: JSONValue]) -> Bool {
        guard case .array(let entries)? = output["destinations"] else { return false }
        return entries.contains { entry in
            guard case .object(let row) = entry else { return false }
            return row["isEligible"] == .bool(true)
        }
    }

    // Xcode lists the active destination first even when the list is truncated.
    // The title alone may survive a rejected switch to an ineligible destination.
    private static func activeDestination(in output: [String: JSONValue]) -> String? {
        guard let title = NativeWorkspaceSelection.string(output["activeDestinationDisplayTitle"]),
              case .array(let entries)? = output["destinations"],
              case .object(let active)? = entries.first, active["isActive"] == .bool(true),
              active["isEligible"] == .bool(true), active["displayTitle"] == .string(title) else { return nil }
        return title
    }

    /// The active entry of a list action's output, by the field that tells it apart from entries
    /// that share its name.
    private static func activeEntry(in output: [String: JSONValue], list: String, identifier: String,
                                    active: String) -> String? {
        if case .array(let entries)? = output[list] {
            for case .object(let entry) in entries where entry["isActive"] == .bool(true) {
                return NativeWorkspaceSelection.string(entry[identifier]) ?? NativeWorkspaceSelection.string(entry["name"])
            }
        }
        return NativeWorkspaceSelection.string(output[active])
    }
}
