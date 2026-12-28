import Foundation
import XcodeMCPWire

package enum NativeToolOutcome: Sendable {
    case succeeded(JSONValue)
    case failed
}

package struct NativeToolContext: Sendable {
    package let artifactsDirectory: URL
    package let artifactsRoot: URL
    package let crashCacheRoot: URL
    package let conversationID: String
    /// A directly launched host has one session and no broker to retain its choices.
    let isStandalone: Bool
    /// The calling session's selection for a headless workspace operation.
    package let selection: NativeWorkspaceSelection?
    package let executionResource: NativeExecutionResource
    let executionScope: NativeExecutionOperations.Scope

    package init(artifactsDirectory: URL, artifactsRoot: URL, conversationID: String, isStandalone: Bool = true,
                 selection: NativeWorkspaceSelection? = nil,
                 executionResource: NativeExecutionResource = NativeExecutionResource(), crashCacheRoot: URL? = nil) {
        self.artifactsDirectory = artifactsDirectory
        self.artifactsRoot = artifactsRoot
        self.crashCacheRoot = crashCacheRoot ?? artifactsRoot.appendingPathComponent("CrashCache", isDirectory: true)
        self.conversationID = conversationID
        self.isStandalone = isStandalone
        self.selection = selection
        self.executionResource = executionResource
        executionScope = NativeExecutionOperations.Scope()
    }

}

@MainActor
package protocol NativeToolBackend: AnyObject, Sendable {
    var origin: [String: JSONValue]? { get }
    func listTools() async throws -> [NativeTool]
    func execute(_ name: String, arguments: [String: JSONValue], context: NativeToolContext) async throws -> AsyncStream<Data>
    func executionResource(for name: String, arguments: [String: JSONValue]) async throws -> NativeExecutionResource
    func finishExecution(_ name: String, context: NativeToolContext, outcome: NativeToolOutcome) async throws
    /// The native identifier resolved for this request, available until result metadata is collected.
    func workspaceIdentifier(for request: URL) -> String?
    /// `_meta` fields for the result of `name`, which completed with `output`.
    func resultMetadata(for name: String, output: JSONValue?, context: NativeToolContext) async -> [String: JSONValue]
    /// A failure that leaves this process unable to serve further requests.
    var processFailure: (any Error)? { get }
    /// Prepares pending requests to drain before shutdown performs final cleanup.
    func beginShutdown()
    func shutdown() async throws
}

extension NativeToolBackend {
    package var origin: [String: JSONValue]? { nil }
    package var processFailure: (any Error)? { nil }
    package func beginShutdown() {}
    package func executionResource(for name: String, arguments: [String: JSONValue]) async throws -> NativeExecutionResource {
        NativeExecutionResource()
    }
    package func finishExecution(_ name: String, context: NativeToolContext, outcome: NativeToolOutcome) async throws {}
    package func resultMetadata(for name: String, output: JSONValue?,
                                context: NativeToolContext) async -> [String: JSONValue] { [:] }
}

@safe
@MainActor
package final class NativeXcodeBackend: NativeToolBackend {
    private let installation: NativeXcodeInstallation
    private let includesGUIBridgeTools: Bool
    private let testableStateNoticeGuard: NativeTestableStateNoticeGuard
    private var executionOperations: NativeExecutionOperations?
    private let bridge: NativeActionBridge
    private let selection: NativeToolSelection
    private let scope: NativeWorkspaceScope
    private let workspaces: NativeWorkspaceRegistry
    private let crashTools: NativeCrashTools
    private let previewTool: NativePreviewTool
    private let selections: NativeWorkspaceSelections
    /// A request starts with no action to finish or abandon. Once the action starts,
    /// reportsSelection records whether its result carries the session's selection.
    private var requestWorkspaces: [URL: (identifier: String, schemeName: String?, reportsSelection: Bool?)] = [:]
    private var actions: [String: NativeActionClass] = unsafe [:]
    private var tools: [String: NativeTool] = [:]
    private var previewBuildInvalidations: [URL: String?] = [:]
    private var catalogTask: Task<[NativeTool], any Error>?

    package init(installation: NativeXcodeInstallation, includesGUIBridgeTools: Bool = false) async throws {
        self.includesGUIBridgeTools = includesGUIBridgeTools
        testableStateNoticeGuard = try NativeTestableStateNoticeGuard()
        self.installation = installation
        bridge = NativeActionBridge(installation: installation)
        selection = try await NativeToolSelection(installation: installation)
        scope = try await NativeWorkspaceScope(installation: installation)
        workspaces = try await NativeWorkspaceRegistry(installation: installation)
        selections = NativeWorkspaceSelections(context: workspaces.selectionContext)
        crashTools = NativeCrashTools(installation: installation)
        previewTool = NativePreviewTool(installation: installation, projectInputs: workspaces.projectInputs)
        try testableStateNoticeGuard.checkFailure()
    }

    package var origin: [String: JSONValue]? {
        installation.origin(kind: "nativeHost", processID: getpid(), toolCancellation: "task")
    }

    package var processFailure: (any Error)? { testableStateNoticeGuard.failure }

    package func listTools() async throws -> [NativeTool] {
        if let catalogTask { return try await catalogTask.value }
        let task = Task { try await loadTools() }
        catalogTask = task
        defer { catalogTask = nil }
        return try await task.value
    }

    private func loadTools() async throws -> [NativeTool] {
        let names = try await selection.publicToolNames()
        let registered = try bridge.registeredActions()
        var nextActions: [String: NativeActionClass] = unsafe [:]
        var nextTools: [String: NativeTool] = [:]
        let published = includesGUIBridgeTools
            ? names.union(GUIXcodeTools.supplementalNames)
            : names.subtracting(GUIXcodeTools.names)
        for name in published.sorted() {
            guard let metadata = registered[name] else {
                throw NativeRuntimeError.unsupportedContract("Public native tool '\(name)' is not registered")
            }
            let action = try unsafe await bridge.actionClass(for: metadata)
            let gui = GUIXcodeTools.names.contains(name)
            let workspaceScoped = gui ? false : try unsafe await scope.isWorkspaceScoped(action)
            let schema = try unsafe await bridge.schema(action: action)
            let tool = try NativeSchemaConverter.tool(from: schema, workspaceScoped: workspaceScoped)
            // The broker executes GUI tools through Apple's bridge; the host supplies only their schemas.
            if !gui { unsafe (nextActions[name] = action) }
            nextTools[name] = unsafe NativePreviewTool.handles(action) ? NativePreviewTool.describe(tool) : tool
        }
        for kind in NativeCrashTools.Kind.allCases {
            nextTools[kind.toolName] = NativeCrashContract.describe(kind)
        }
        unsafe (actions = nextActions)
        tools = nextTools
        return nextTools.values.sorted { $0.name < $1.name }
    }

    package func executionResource(for name: String, arguments: [String: JSONValue]) async throws -> NativeExecutionResource {
        if tools[name] == nil { _ = try await listTools() }
        guard let tool = tools[name] else {
            throw NativeRuntimeError.invalidRequest("Unknown native tool '\(name)'")
        }
        if Self.bypassesCrashWorkspace(name, arguments: arguments) {
            return NativeExecutionResource()
        }
        let heavy = ["BuildProject", "RunProject", "RunAllTests", "RunSomeTests", "RenderPreview", "RunCodeSnippet"].contains(name)
        if name == "XcodeOpenWorkspace", case .string(let path) = arguments["path"] {
            return NativeExecutionResource(workspace: try workspaces.executionKey(for: path), heavy: heavy)
        }
        if tool.acceptsWorkspaceIdentifier, case .string(let selector) = arguments["workspaceIdentifier"] {
            return NativeExecutionResource(workspace: try workspaces.executionKey(for: selector), heavy: heavy)
        }
        return NativeExecutionResource(processExclusive: tool.requiresPreviewBuildInvalidation, heavy: heavy)
    }

    package func execute(_ name: String, arguments: [String: JSONValue], context: NativeToolContext) async throws -> AsyncStream<Data> {
        try workspaces.beginExecution(request: context.artifactsDirectory, workspace: context.executionResource.workspace)
        try testableStateNoticeGuard.checkFailure()
        if tools[name] == nil { _ = try await listTools() }
        try Task.checkCancellation()
        guard let tool = tools[name] else {
            throw NativeRuntimeError.invalidRequest("Unknown native tool '\(name)'")
        }
        if Self.bypassesCrashWorkspace(name, arguments: arguments),
           let kind = NativeCrashTools.Kind(rawValue: name) {
            let input = try JSONSerialization.data(withJSONObject: arguments.mapValues(\.foundationObject))
            return try crashTools.execute(kind, input: input, context: context)
        }
        if ["BuildProject", "RunProject", "RunAllTests", "RunSomeTests", "DeviceInteractionInstallAndRun"].contains(name), executionOperations == nil {
            executionOperations = try NativeExecutionOperations()
        }
        if ["RunAllTests", "RunSomeTests"].contains(name) {
            context.executionScope.prepareTestHosts()
        }
        try await NativeErrorPresentation.$capture.withValue(nil) {
            do {
                try await workspaces.closeRemovedWorkspaces(request: context.artifactsDirectory)
                let registered = try workspaces.registeredIdentifiers()
                selections.retain(registered)
                try await previewTool.retainWorkspaces(registered)
            }
            catch { NativeErrorPresentation.reportBackground("Native workspace cleanup failed: \(error)") }
            try Task.checkCancellation()
        }
        var arguments = arguments
        let isPreview: Bool
        if let action = unsafe actions[name] { isPreview = unsafe NativePreviewTool.handles(action) }
        else { isPreview = false }
        let invalidatesPreviewBuild = !isPreview && tool.requiresPreviewBuildInvalidation
        if invalidatesPreviewBuild, !tool.workspaceScoped {
            previewBuildInvalidations.updateValue(nil, forKey: context.artifactsDirectory)
            previewTool.invalidateReusableBuild(workspaceIdentifier: nil)
        }
        if name == "XcodeOpenWorkspace", case .string(let path) = arguments["path"] {
            arguments["path"] = .string(NativeWorkspaceRegistry.workspacePath(for: path))
            try await workspaces.prepareOpen(path: path, request: context.artifactsDirectory)
        }
        if tool.acceptsWorkspaceIdentifier, case .string(let selector) = arguments["workspaceIdentifier"] {
            arguments["workspaceIdentifier"] = .string(try await workspaces.resolve(
                selector, opensIfMissing: name != "XcodeCloseWorkspace", request: context.artifactsDirectory))
            try Task.checkCancellation()
        }
        if invalidatesPreviewBuild, tool.workspaceScoped {
            let identifier: String?
            if case .string(let value) = arguments["workspaceIdentifier"] { identifier = value }
            else { identifier = nil }
            previewBuildInvalidations.updateValue(identifier, forKey: context.artifactsDirectory)
            previewTool.invalidateReusableBuild(workspaceIdentifier: identifier)
        }
        if tool.workspaceScoped, case .string(let identifier) = arguments["workspaceIdentifier"] {
            try await workspaces.prepareDebugger(for: identifier)
        }
        var reportsSelection: Bool?
        if tool.acceptsWorkspaceIdentifier, case .string(let identifier) = arguments["workspaceIdentifier"] {
            // XcodeSwitchScheme returns only the short name, even for a qualified request.
            let schemeName = NativeWorkspaceSelection.string(arguments["schemeName"])
            requestWorkspaces[context.artifactsDirectory] = (identifier, schemeName, nil)
            // The request holds the workspace's execution permit, so no other session's operation
            // runs between applying this session's selection and the action.
            let requested = requestedSelection(in: identifier, context: context)
            reportsSelection = try await selections.prepare(
                for: name, requested: requested, in: identifier
            ) { [self] tool, arguments in try await runInternal(tool, arguments: arguments, context: context) }
        }
        try Task.checkCancellation()
        arguments["temporaryArtifactsPath"] = .string(context.artifactsDirectory.path)
        arguments["conversationID"] = .string(context.conversationID)
        if isPreview { arguments = NativePreviewTool.prepareArguments(arguments) }
        let input = try JSONSerialization.data(withJSONObject: arguments.mapValues(\.foundationObject))
        if let kind = NativeCrashTools.Kind(rawValue: name) {
            requestWorkspaces[context.artifactsDirectory]?.reportsSelection = reportsSelection
            return try crashTools.execute(kind, input: input, context: context)
        }
        guard let action = unsafe actions[name] else {
            throw NativeRuntimeError.invalidRequest("Unknown native tool '\(name)'")
        }
        if isPreview || name == "RunCodeSnippet" {
            requestWorkspaces[context.artifactsDirectory]?.reportsSelection = reportsSelection
            let native: @MainActor @Sendable () async throws -> AsyncStream<Data> = { [self] in
                guard let action = unsafe actions[name] else {
                    throw NativeRuntimeError.invalidRequest("Unknown native tool '\(name)'")
                }
                return try unsafe await bridge.execute(action: action, input: input, context: context)
            }
            if name == "RunCodeSnippet" {
                return try await previewTool.runCodeSnippet(input: input, context: context, native: native)
            }
            let outputSchema: JSONValue?
            if case .object(let descriptor) = tools[name]?.descriptor { outputSchema = descriptor["outputSchema"] }
            else { outputSchema = nil }
            return try unsafe await previewTool.execute(inputType: scope.inputType(for: action), input: input,
                artifactsRoot: context.artifactsRoot, request: context.artifactsDirectory, outputSchema: outputSchema, native: native)
        }
        let updates = try unsafe await bridge.execute(action: action, input: input, context: context)
        requestWorkspaces[context.artifactsDirectory]?.reportsSelection = reportsSelection
        return updates
    }

    private func requestedSelection(in workspace: String, context: NativeToolContext) -> NativeWorkspaceSelection? {
        context.selection ?? (context.isStandalone ? selections.standaloneSelection(in: workspace) : nil)
    }

    private static func bypassesCrashWorkspace(_ name: String, arguments: [String: JSONValue]) -> Bool {
        guard let kind = NativeCrashTools.Kind(rawValue: name) else { return false }
        switch kind {
        case .read, .start, .wait, .cancel, .resume:
            return true
        case .sync:
            if case .string = arguments["cursor"] { return true }
            if case .string = arguments["bundle_id"], case .string = arguments["platform"] { return true }
            return false
        }
    }

    package func workspaceIdentifier(for request: URL) -> String? {
        requestWorkspaces[request]?.identifier
    }

    package func resultMetadata(for name: String, output: JSONValue?,
                                context: NativeToolContext) async -> [String: JSONValue] {
        let run: NativeWorkspaceSelections.Run = { [self] tool, arguments in
            try await runInternal(tool, arguments: arguments, context: context)
        }
        let selection: NativeWorkspaceSelection?
        let workspace: String
        // Opening or creating a workspace runs under its permit or exclusively in the process, so
        // the new workspace's selection can be read for the session that opened it.
        let opening = name == "XcodeOpenWorkspace" || name == "XcodeNewProject"
        if opening {
            guard case .object(let fields)? = output,
                  let identifier = NativeWorkspaceSelection.string(fields["workspaceIdentifier"]) else { return [:] }
            workspace = identifier
            selection = await selections.selectionAfterChange(in: identifier,
                reportedScheme: NativeWorkspaceSelection.string(fields["activeScheme"]), run: run)
        } else if let request = requestWorkspaces.removeValue(forKey: context.artifactsDirectory) {
            workspace = request.identifier
            let requested = requestedSelection(in: workspace, context: context)
            if let reportsSelection = request.reportsSelection {
                var fields: [String: JSONValue]?
                if case .object(let object)? = output { fields = object }
                selection = await selections.finish(
                    name, changesWorkspace: tools[name]?.requiresPreviewBuildInvalidation ?? true, output: fields,
                    reportsSelection: reportsSelection, requested: requested, requestedScheme: request.schemeName,
                    in: workspace, run: run)
            } else {
                // A workspace found via XcodeListWorkspaces has no session choice
                // until its first request, which may itself time out during discovery.
                selection = requested == nil ? selections.pendingSelection(in: workspace) : nil
            }
        } else {
            return [:]
        }
        if context.isStandalone, let selection {
            selections.recordStandaloneSelection(selection, in: workspace, opening: opening)
        }
        return selection.map { [NativeWorkspaceSelection.metadataKey: $0.json] } ?? [:]
    }

    /// Runs a native action outside a client request and returns its structured output.
    private func runInternal(_ name: String, arguments: [String: JSONValue],
                             context: NativeToolContext) async throws -> [String: JSONValue] {
        guard let action = unsafe actions[name] else {
            throw NativeToolExecutionError(message: "This Xcode has no \(name) action")
        }
        // Files that the action writes are not part of the client's result.
        let artifacts = context.artifactsRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: artifacts) }
        var arguments = arguments
        arguments["temporaryArtifactsPath"] = .string(artifacts.path)
        arguments["conversationID"] = .string(context.conversationID)
        let input = try JSONSerialization.data(withJSONObject: arguments.mapValues(\.foundationObject))
        var outcome: Result<[String: JSONValue], any Error>?
        // The stream ends after the native producer's cleanup, so the action is consumed to its end
        // before the next one starts in the workspace.
        for await data in try unsafe await bridge.execute(action: action, input: input, context: context) {
            guard outcome == nil else { continue }
            outcome = Self.internalOutcome(of: data, action: name)
        }
        try Task.checkCancellation()
        guard let outcome else { throw NativeRuntimeError.invocation("\(name) ended without a result") }
        return try outcome.get()
    }

    /// The result that an internal action's event carries, or `nil` for a progress update.
    private static func internalOutcome(of data: Data, action name: String) -> Result<[String: JSONValue], any Error>? {
        guard case .object(let event)? = (try? JSONSerialization.jsonObject(with: data)).flatMap(JSONValue.init(any:)),
              case .string(let type)? = event["type"] else {
            return .failure(NativeRuntimeError.unsupportedContract("Native action emitted an unsupported event"))
        }
        switch type {
        case "completed":
            guard case .object(let output)? = event["data"] else {
                return .failure(NativeRuntimeError.unsupportedContract("\(name) completed without structured output"))
            }
            return .success(output)
        case "error":
            return .failure(NativeToolExecutionError(message: NativeWorkspaceSelection.string(event["data"]) ?? "\(name) failed"))
        default:
            return nil
        }
    }

    package func beginShutdown() {
        catalogTask?.cancel()
        crashTools.cancelPendingOperations()
        previewTool.cancelPendingOperations()
    }

    package func finishExecution(_ name: String, context: NativeToolContext, outcome: NativeToolOutcome) async throws {
        defer {
            workspaces.endExecution(request: context.artifactsDirectory)
            if let request = requestWorkspaces.removeValue(forKey: context.artifactsDirectory), request.reportsSelection != nil {
                selections.abandon(name, changesWorkspace: tools[name]?.requiresPreviewBuildInvalidation ?? true,
                                   in: request.identifier)
            }
        }
        if Task.isCancelled { context.executionScope.cancel() }
        await context.executionScope.finishCancellation()
        await previewTool.finishExecution(request: context.artifactsDirectory)
        await crashTools.finishExecution(request: context.artifactsDirectory)
        await bridge.finishExecution(request: context.artifactsDirectory)
        var failures: [String] = []
        let launch = NativeApplicationLaunch.Continuation(tool: name, outcome: outcome)
        do { try await context.executionScope.finish(continuingLaunch: launch) }
        catch { failures.append(String(describing: error)) }
        do { try executionOperations?.checkFailure() }
        catch { failures.append(String(describing: error)) }
        if let identifier = previewBuildInvalidations.removeValue(forKey: context.artifactsDirectory) {
            // A native action's stream can overlap rendering before its mutation finishes.
            previewTool.invalidateReusableBuild(workspaceIdentifier: identifier)
        }
        do {
            try workspaces.finishOpen(request: context.artifactsDirectory)
            try await previewTool.retainWorkspaces(workspaces.registeredIdentifiers())
        } catch { failures.append(String(describing: error)) }
        do { try testableStateNoticeGuard.checkFailure() }
        catch { failures.append(String(describing: error)) }
        if !failures.isEmpty { throw NativeRuntimeError.invocation(failures.joined(separator: "; ")) }
    }

    package func shutdown() async throws {
        catalogTask?.cancel()
        if let catalogTask { _ = try? await catalogTask.value }
        var failures: [String] = []
        do { try await crashTools.shutdown() } catch { failures.append(String(describing: error)) }
        do { try await previewTool.shutdown() } catch { failures.append(String(describing: error)) }
        await bridge.shutdown()
        do { try await workspaces.closeAllWorkspaces() } catch { failures.append(String(describing: error)) }
        do { try testableStateNoticeGuard.checkFailure() } catch { failures.append(String(describing: error)) }
        if !failures.isEmpty { throw NativeRuntimeError.invocation(failures.joined(separator: "; ")) }
    }
}
