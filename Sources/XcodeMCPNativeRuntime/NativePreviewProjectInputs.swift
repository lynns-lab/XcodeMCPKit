import ABIBridge
import ABIBridgeCore
import ABIBridgeCore.Backend
import Foundation

/// Keeps project models current for session selections and preview builds, and tracks reusable build inputs.
@safe
@MainActor
final class NativePreviewProjectInputs {
    private let runtime = ABIRuntime.shared

    private var synchronizedProjects: [ObjectIdentifier: ProjectSynchronization] = [:]

    private struct ProjectSnapshot: Equatable {
        let containers: Set<ObjectIdentifier>
        let inputs: NativePreviewInputSnapshot
        let complete: Bool
    }

    private final class ProjectSynchronization {
        weak var workspace: AnyObject?
        let snapshot: ProjectSnapshot
        let synchronizedForBuild: Bool

        init(workspace: AnyObject, snapshot: ProjectSnapshot, synchronizedForBuild: Bool) {
            self.workspace = workspace
            self.snapshot = snapshot
            self.synchronizedForBuild = synchronizedForBuild
        }
    }

    /// The first selection observes the open model. After a project save, wait
    /// for Xcode to replace it before reading the scheme or restoring a destination.
    @discardableResult
    func prepareSelection(in workspace: AnyObject) async throws -> AnyObject? {
        try Task.checkCancellation()
        let identifier = ObjectIdentifier(workspace)
        let previous = synchronizedProjects[identifier].flatMap { $0.workspace === workspace ? $0 : nil }
        guard let current = try? await projectConfigurationSnapshot(in: workspace, reusing: previous?.snapshot) else { return nil }
        if let previous {
            if previous.snapshot != current {
                try await refreshProjectContainers(in: workspace, forSelection: current)
            }
        } else {
            synchronizedProjects = synchronizedProjects.filter { $0.value.workspace != nil }
            synchronizedProjects[identifier] = ProjectSynchronization(
                workspace: workspace, snapshot: current, synchronizedForBuild: false)
        }
        // The scheme and destination can survive a reload that changes their eligibility.
        return synchronizedProjects[identifier]
    }

    func synchronizeProjectContainers(in workspace: AnyObject) async throws {
        try await refreshProjectContainers(in: workspace, forSelection: nil)
    }

    private func refreshProjectContainers(in workspace: AnyObject, forSelection observed: ProjectSnapshot?) async throws {
        try Task.checkCancellation()
        synchronizedProjects = synchronizedProjects.filter { $0.value.workspace != nil }
        let identifier = ObjectIdentifier(workspace)
        if observed == nil, let previous = synchronizedProjects[identifier], previous.workspace === workspace,
           previous.synchronizedForBuild, let current = try? await projectConfigurationSnapshot(in: workspace),
           current.complete, current == previous.snapshot {
            return
        }
        let synchronizationStartedAt = Date()
        guard let containers = try NativeObjCGetters.object(workspace, selector: "referencedContainers") as? NSSet else {
            throw NativeRuntimeError.unsupportedContract("The native workspace has no referenced containers")
        }
        var updates: [(valid: NativeBoundObjCMethod<Bool>, edited: NativeBoundObjCMethod<Bool>,
                       invalidate: () throws -> Void, queue: OperationQueue)] = []
        var inputFiles: [(invalidate: NativeBoundObjCMethod<Void>, modificationDate: NativeBoundObjCMethod<AnyObject?>)] = []
        func addInputFile(_ filePath: AnyObject) throws {
            let path = runtime.object(filePath)
            inputFiles.append((
                    try path.resolveAndWait(.objc(.method("invalidateFilePath", as: (() -> Void).self))),
                    try path.resolveAndWait(.objc(.method("modificationDate", as: (() -> AnyObject?).self)))
                ))
        }
        for case let container as NSObject in containers.allObjects
            where container !== workspace && container.responds(to: NSSelectorFromString("pbxProject")) {
            let native = runtime.object(container)
            let valid = try native.resolveAndWait(.objc(.method("isValid", as: (() -> Bool).self)))
            guard try unsafe valid.unsafeInvoke() else { continue }
            let edited = try native.resolveAndWait(.objc(.method("containerEditedByUserInUI", as: (() -> Bool).self)))
            guard try unsafe !edited.unsafeInvoke() else { continue }
            let invalidate: () throws -> Void
            if container.responds(to: NSSelectorFromString("_invalidateContainerToDiscardInMemoryRepresentation:")) {
                let method = try native.resolveAndWait(.objc(.method("_invalidateContainerToDiscardInMemoryRepresentation:", as: ((Bool) -> Void).self)))
                invalidate = { try unsafe method.unsafeInvoke(true) }
            } else {
                let method = try native.resolveAndWait(.objc(.method("_invalidateContainerToDiscardInMemoryRepresentation", as: (() -> Void).self)))
                invalidate = { try unsafe method.unsafeInvoke() }
            }
            guard let graph = try NativeObjCGetters.object(container, selector: "objectGraph"),
                  let queue = try NativeObjCGetters.object(graph, selector: "changeQueue") as? OperationQueue else {
                throw NativeRuntimeError.unsupportedContract("A native project container has no model change queue")
            }
            let dataFiles = try native.resolveAndWait(.objc(.method("_containerDataFilePaths", as: (() -> NSArray).self)))
            for filePath in try unsafe dataFiles.unsafeInvoke() { try addInputFile(filePath as AnyObject) }
            updates.append((valid, edited, invalidate, queue))
        }
        guard !updates.isEmpty else {
            if let observed {
                synchronizedProjects[identifier] = ProjectSynchronization(
                    workspace: workspace, snapshot: observed, synchronizedForBuild: false)
            }
            return
        }
        if let configuration = try configurationFilePaths(in: containers) {
            for filePath in configuration.paths.values { try addInputFile(filePath) }
        }
        func refresh() async throws {
            // Replacement containers use these dates; configuration parsers also reuse the vnode's derived cache.
            for file in inputFiles {
                try unsafe file.invalidate.unsafeInvoke()
                _ = try unsafe file.modificationDate.unsafeInvoke()
            }
            var queues: [OperationQueue] = []
            var seen: Set<ObjectIdentifier> = []
            for update in updates {
                if seen.insert(ObjectIdentifier(update.queue)).inserted { queues.append(update.queue) }
                // Invalidating one container can also replace another referenced container.
                guard try unsafe update.valid.unsafeInvoke(), try unsafe !update.edited.unsafeInvoke() else { continue }
                try update.invalidate()
            }
            for queue in queues {
                await withCheckedContinuation { continuation in
                    queue.addBarrierBlock { continuation.resume() }
                }
            }
            try Task.checkCancellation()
        }
        // A request to inspect a workspace must not cancel a running build.
        if observed != nil { try await refresh() }
        else { try await suspendingBuilds(in: workspace, refresh) }
        // A stable future-dated file may select a destination but cannot certify
        // a build. Leave files that changed during the refresh for the next read.
        let previous = synchronizedProjects[identifier]
        if let current = try? await projectConfigurationSnapshot(in: workspace) {
            let predatesRefresh = current.inputs.predates(synchronizationStartedAt)
            if predatesRefresh || current.inputs == observed?.inputs {
                synchronizedProjects[identifier] = ProjectSynchronization(
                    workspace: workspace, snapshot: current, synchronizedForBuild: predatesRefresh && current.complete)
                return
            }
        }
        if let previous, previous.workspace === workspace {
            synchronizedProjects[identifier] = ProjectSynchronization(
                workspace: workspace, snapshot: previous.snapshot, synchronizedForBuild: false)
        }
    }

    private func suspendingBuilds(in workspace: AnyObject, _ refresh: () async throws -> Void) async throws {
        guard let environment = try NativeObjCGetters.object(workspace, selector: "executionEnvironment") else {
            throw NativeRuntimeError.unsupportedContract("The native workspace has no execution environment")
        }
        let disable = try runtime.object(environment).resolveAndWait(
            .objc(.method("disableSubmissionOfBuildOperationsWithReason:", as: ((String) -> Void).self)))
        let enable = try runtime.object(environment).resolveAndWait(.objc(.method("enableSubmissionOfBuildOperationsWithReason:", as: ((String) -> Void).self)))
        typealias Completion = @convention(block) () -> Void
        let cancel = try runtime.object(workspace).resolveAndWait(
            .objc(.method("_cancelOngoingBuildWithCompletionBlockIfNeeded:", as: ((Completion?) -> Bool).self)))
        let reason = "Synchronizing preview project inputs"
        try Task.checkCancellation()
        try unsafe disable.unsafeInvoke(reason)
        let outcome: Swift.Result<Void, any Error>
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let completed: Completion = { continuation.resume() }
                do {
                    // A false result means no build was queued and the callback will not run.
                    if try unsafe !cancel.unsafeInvoke(completed) { continuation.resume() }
                } catch { continuation.resume(throwing: error) }
            }
            try Task.checkCancellation()
            try await refresh()
            outcome = .success(())
        } catch { outcome = .failure(error) }
        do { try unsafe enable.unsafeInvoke(reason) }
        catch {
            let operation: String
            switch outcome {
            case .success: operation = "Native preview project synchronization completed"
            case .failure(let failure): operation = String(describing: failure)
            }
            throw NativeRuntimeError.invocation("\(operation); failed to resume native build submissions: \(error)")
        }
        try outcome.get()
    }

    private func projectConfigurationSnapshot(in workspace: AnyObject, reusing previous: ProjectSnapshot? = nil) async throws -> ProjectSnapshot? {
        guard let containers = try NativeObjCGetters.object(workspace, selector: "referencedContainers") as? NSSet else { return nil }
        let members = Set(containers.allObjects.map { ObjectIdentifier($0 as AnyObject) })
        // Xcode can load more referenced projects after the workspace first opens.
        if let previous, previous.complete, previous.containers == members,
           (try? await previous.inputs.matchesCurrentFiles()) == true { return previous }
        // Even when optional includes prevent build reuse, keep observing the project files.
        let configuration = try? configurationFilePaths(in: containers)
        var complete = configuration?.complete == true
        var roots: Set<URL> = []
        var missing: Set<URL> = []
        if let configuration {
            // Incomplete configurations are rediscovered on every check. Including
            // a missing file's parent would invalidate the model on every sibling save.
            for file in configuration.paths.keys {
                if FileManager.default.fileExists(atPath: file.path) { roots.insert(file) }
                else { complete = false }
            }
        }
        for case let container as NSObject in containers.allObjects
            where container !== workspace && container.responds(to: NSSelectorFromString("pbxProject")) {
            let dataFiles = try runtime.object(container).resolveAndWait(.objc(.method("_containerDataFilePaths", as: (() -> NSArray).self)))
            for filePath in try unsafe dataFiles.unsafeInvoke() {
                guard let url = try NativeObjCGetters.object(filePath as AnyObject, selector: "fileURL") as? URL,
                      url.isFileURL, url.path.hasPrefix("/") else { return nil }
                if FileManager.default.fileExists(atPath: url.path) { roots.insert(url) }
                else if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                    // A dangling link exists to lstat but its destination cannot be captured.
                    complete = false
                } else { missing.insert(url) }
            }
        }
        let inputs = try await NativePreviewInputSnapshot.capture(roots: Array(roots), missingInputs: missing)
        return ProjectSnapshot(containers: members, inputs: inputs, complete: complete)
    }

    private func configurationFilePaths(in containers: NSSet) throws -> (paths: [URL: AnyObject], complete: Bool)? {
        var baseFiles: [URL: AnyObject] = [:]
        var watchedFiles: [URL: AnyObject] = [:]
        for entry in containers.allObjects {
            guard let container = entry as? NSObject else { return nil }
            guard container.responds(to: NSSelectorFromString("pbxProject")) else { continue }
            guard let project = try NativeObjCGetters.object(container, selector: "pbxProject"),
                  let targets = try NativeObjCGetters.object(project, selector: "targets") as? NSArray else { return nil }
            for owner in [project] + targets.map({ $0 as AnyObject }) {
                guard let list = try NativeObjCGetters.object(owner, selector: "buildConfigurationList"),
                      let configurations = try NativeObjCGetters.object(list, selector: "buildConfigurations") as? NSArray else { return nil }
                for configuration in configurations {
                    let configuration = configuration as AnyObject
                    guard try NativeObjCGetters.object(configuration, selector: "baseConfigurationAnchoredReference") != nil else { continue }
                    guard let reference = try NativeObjCGetters.object(configuration, selector: "resolvedBaseConfigurationReference"),
                          let path = try NativeObjCGetters.object(reference, selector: "resolvedAbsolutePath") as? String,
                          path.hasPrefix("/"),
                          let filePath = try NativeObjCGetters.object(path as NSString, selector: "dvt_absoluteFilePath") else { return nil }
                    baseFiles[URL(filePath: path).standardizedFileURL] = filePath
                    let watched = try unsafe runtime.object(configuration).value(forObjCIvar: "_watchedBaseConfigurationFilePaths", as: NSSet?.self)
                    for filePath in watched?.allObjects ?? [] {
                        guard let url = try NativeObjCGetters.object(filePath as AnyObject, selector: "fileURL") as? URL,
                              url.isFileURL, url.path.hasPrefix("/") else { return nil }
                        watchedFiles[url.standardizedFileURL] = filePath as AnyObject
                    }
                }
            }
        }
        func isDirectory(_ url: URL) -> Bool {
            var directory: ObjCBool = false
            return unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
        }
        var paths = baseFiles.merging(watchedFiles) { base, _ in base }
        var complete = true
        for (url, file) in paths {
            if isDirectory(url) {
                paths[url] = nil
                complete = false
                continue
            }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                complete = false
                continue
            }
            if baseFiles[url] != nil, text.utf8.contains(0x23), watchedFiles[url] == nil { complete = false }
            guard text.utf8.contains(0x3f) else { continue }
            // A missing optional include can be absent from Xcode's watched
            // set. Observe the candidates parsed by Xcode, without certifying
            // reuse of a build that may depend on other include search paths.
            complete = false
            let cached = try runtime.object(file).resolveAndWait(
                .objc(.method("cachedValueForKey:", as: ((AnyObject) -> AnyObject?).self)))
            guard let parsed = try unsafe cached.unsafeInvoke("XCSimpleFilePreprocessorParsedFile" as NSString) else { continue }
            let statements: [NSObject] = try NativeObjCGetters.array(parsed, selector: "statements")
            for statement in statements where statement.responds(to: NSSelectorFromString("pathFragment")) {
                guard try NativeObjCGetters.boolean(statement, selector: "isOptional"),
                      let path = try NativeObjCGetters.optionalString(statement, selector: "pathFragment") else { continue }
                let include = URL(filePath: path, relativeTo: url.deletingLastPathComponent()).standardizedFileURL
                let candidates = include.pathExtension.isEmpty ? [include, include.appendingPathExtension("xcconfig")] : [include]
                for candidate in candidates where paths[candidate] == nil && !isDirectory(candidate) {
                    paths[candidate] = try NativeObjCGetters.object(candidate.path as NSString, selector: "dvt_absoluteFilePath")
                }
            }
        }
        return (paths, complete)
    }

    func inputRoots(workspace: AnyObject, build: NativePreviewBuild.Result, source: URL, excluding: Set<URL> = []) throws -> (roots: [URL], missing: Set<URL>)? {
        guard let declaredInputFiles = build.declaredInputFiles,
              let containers = try NativeObjCGetters.object(workspace, selector: "referencedContainers") as? NSSet,
              let configuration = try configurationFilePaths(in: containers), configuration.complete else { return nil }
        guard let filePath = try NativeObjCGetters.object(workspace, selector: "representingFilePath"),
              let workspaceURL = try NativeObjCGetters.object(filePath, selector: "fileURL") as? URL else {
            throw NativeRuntimeError.unsupportedContract("The native workspace has no representing file URL")
        }
        // Native builder invalidation owns workspace configuration; these trees also detect disk edits synchronously.
        var roots: Set<URL> = [workspaceURL]
        var missing: Set<URL> = []
        for case let container as NSObject in containers.allObjects
            where container.responds(to: NSSelectorFromString("pbxProject")) {
            let dataFiles = try runtime.object(container).resolveAndWait(.objc(.method("_containerDataFilePaths", as: (() -> NSArray).self)))
            for filePath in try unsafe dataFiles.unsafeInvoke() {
                guard let url = try NativeObjCGetters.object(filePath as AnyObject, selector: "fileURL") as? URL,
                      url.isFileURL, url.path.hasPrefix("/") else { return nil }
                // Native containers include alternate project formats that need not exist on disk.
                if FileManager.default.fileExists(atPath: url.path) { roots.insert(url) }
                else { missing.insert(url) }
            }
        }
        roots.formUnion(configuration.paths.keys)
        roots.formUnion(declaredInputFiles)
        var sources: Set<URL> = [source]
        var pending = build.targets + build.previewRoots
        while let target = pending.popLast() {
            sources.formUnion(target.sourceFiles)
            pending += target.dependencies
        }
        sources = NativePreviewBuildInputs.removingGeneratedPaths(from: sources, generatedPaths: build.generatedInputPaths)
        let sourceDirectories = try Set(sources.map { source in
            guard source.isFileURL, source.path.hasPrefix("/") else {
                throw NativeRuntimeError.unsupportedContract("A native build source has no absolute file URL: \(source)")
            }
            return source.deletingLastPathComponent().standardizedFileURL
        })
        var packageSearches: Set<String> = []
        for sourceDirectory in sourceDirectories {
            roots.insert(sourceDirectory)
            var directory = sourceDirectory
            while packageSearches.insert(directory.path).inserted {
                if FileManager.default.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                    roots.insert(directory)
                    break
                }
                let parent = directory.deletingLastPathComponent().standardizedFileURL
                if parent.path == directory.path { break }
                directory = parent
            }
        }
        struct RootFact {
            let url: URL
            let path: String
            let components: [String]
        }
        let unique = Set(roots.map(\.standardizedFileURL))
        let facts: [RootFact] = unique.map {
            RootFact(url: $0, path: $0.path, components: $0.pathComponents)
        }
        let normalized = facts.sorted { left, right in
            if left.components.count == right.components.count { return left.path < right.path }
            return left.components.count < right.components.count
        }
        var exclusionIDs: [[String]: Int] = [:]
        for excluded in excluding.union(build.inputCaptureExclusions) {
            for path in [excluded.standardizedFileURL.pathComponents,
                         excluded.resolvingSymlinksInPath().pathComponents] {
                if exclusionIDs[path] == nil { exclusionIDs[path] = exclusionIDs.count }
            }
        }
        var result: [URL] = []
        var retained: [[String]: [Set<Int>]] = [:]
        for candidate in normalized {
            var candidateExclusions: Set<Int> = []
            for path in [candidate.components, candidate.url.resolvingSymlinksInPath().pathComponents] {
                var prefix: [String] = []
                prefix.reserveCapacity(path.count)
                for component in path {
                    prefix.append(component)
                    if let id = exclusionIDs[prefix] { candidateExclusions.insert(id) }
                }
            }
            var prefix: [String] = []
            prefix.reserveCapacity(candidate.components.count)
            var covered = false
            for component in candidate.components {
                prefix.append(component)
                if let parents = retained[prefix], parents.contains(where: {
                    candidateExclusions.isSubset(of: $0)
                }) {
                    covered = true
                    break
                }
            }
            if !covered {
                result.append(candidate.url)
                retained[candidate.components, default: []].append(candidateExclusions)
            }
        }
        return (result, missing)
    }
}
