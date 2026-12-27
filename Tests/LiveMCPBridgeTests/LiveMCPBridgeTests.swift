import Foundation
import Testing
import XcodeMCPKit
import XcodeMCPServerKit

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["XCODE_MCP_RUN_NATIVE_TESTS"] == "1"))
struct NativeHostLiveTests {
    @Test func packageManifestAndDirectoryShareOneNativeWorkspace() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackageWorkspaceProbe-\(UUID().uuidString)", isDirectory: true)
        let source = directory.appendingPathComponent("Sources/PackageWorkspaceProbe/Probe.swift")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest = directory.appendingPathComponent("Package.swift")
        let script = directory.appendingPathComponent("Sources/Script/Tool.swift")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "var number = 41\nlet answer = number + 1\n".write(to: script, atomically: true, encoding: .utf8)
        let dependencySource = directory.appendingPathComponent("Dependency/Sources/SlowDependency/Dependency.swift")
        try FileManager.default.createDirectory(at: dependencySource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        import Foundation
        public let dependencyValue = 1
        public var marker: URL? { Bundle.module.url(forResource: "Dependency", withExtension: "txt") }
        """.write(to: dependencySource, atomically: true, encoding: .utf8)
        for (file, name) in [(source, "Probe.txt"), (dependencySource, "Dependency.txt")] {
            try Data(name.utf8).write(to: file.deletingLastPathComponent().appendingPathComponent(name))
        }
        // Keep dependency resolution pending beyond the native registry's ten-second destination timer.
        try """
        // swift-tools-version: 6.3
        import Foundation
        import PackageDescription
        Thread.sleep(forTimeInterval: 12)
        let package = Package(name: "SlowDependency", products: [
            .library(name: "SlowDependency", targets: ["SlowDependency"])
        ], targets: [.target(name: "SlowDependency", resources: [.process("Dependency.txt")])])
        """.write(to: directory.appendingPathComponent("Dependency/Package.swift"), atomically: true, encoding: .utf8)
        try """
        // swift-tools-version: 6.3
        import PackageDescription
        let package = Package(name: "PackageWorkspaceProbe", products: [
            .executable(name: "PackageWorkspaceProbe", targets: ["PackageWorkspaceProbe"]),
            .executable(name: "Script", targets: ["Script"])
        ], dependencies: [.package(path: "Dependency")], targets: [
            .executableTarget(name: "PackageWorkspaceProbe", dependencies: [.product(name: "SlowDependency", package: "Dependency")],
                resources: [.process("Probe.txt")]),
            .executableTarget(name: "Script")
        ])
        """.write(to: manifest, atomically: true, encoding: .utf8)
        let contents = """
        import Foundation
        import SlowDependency
        fileprivate let value = 41
        @main struct Probe { static func main() { print("app entry point") } }
        """
        try contents.write(to: source, atomically: true, encoding: .utf8)

        let client = try await XcodeMCP(configuration: .init(transport: .nativeHost(), requestTimeout: .seconds(120)))
        do {
            let fromManifest = try await client.callTool("XcodeOpenWorkspace", arguments: ["path": .string(manifest.path)])
            #expect(!fromManifest.isError)
            let fromDirectory = try await client.callTool("XcodeOpenWorkspace", arguments: ["path": .string(directory.path)])
            #expect(!fromDirectory.isError)
            let identifier = try #require(fromManifest.structuredContent?["workspaceIdentifier"])
            #expect(fromDirectory.structuredContent?["workspaceIdentifier"] == identifier)
            let closed = try await client.callTool("XcodeCloseWorkspace", arguments: ["workspaceIdentifier": .string(manifest.path)])
            #expect(!closed.isError)
            let selected = try await client.callTool("XcodeSwitchScheme", arguments: [
                "workspaceIdentifier": .string(manifest.path), "schemeName": "PackageWorkspaceProbe",
            ])
            try #require(!selected.isError)
            let schemes = try await client.callTool("XcodeListSchemes", arguments: ["workspaceIdentifier": .string(manifest.path)])
            #expect(!schemes.isError)
            #expect(schemes.structuredContent?["activeSchemeName"] == .string("PackageWorkspaceProbe"))
            let selection = try await client.callTool("XcodeSwitchRunDestination", arguments: [
                "workspaceIdentifier": .string(manifest.path), "displayTitle": "My Mac",
            ])
            try #require(!selection.isError)
            var arguments: [String: MCPJSONValue] = [
                "workspaceIdentifier": .string(manifest.path),
                "sourceFilePath": "PackageWorkspaceProbe/Sources/PackageWorkspaceProbe/Probe.swift",
                "purpose": "Read a file-private value and its package dependency",
                "codeSnippet": "import Foundation\nprint(missingValue)",
            ]
            let failure = try await client.callTool("RunCodeSnippet", arguments: arguments)
            #expect(failure.isError)
            let error = try #require(failure.structuredContent?["error"])
            #expect(error["summary"]?.stringValue?.contains("missingValue") == true)
            #expect(error["summary"]?.stringValue?.contains(":2:7: error:") == true)
            let path = try #require(error["detailsPath"]?.stringValue)
            #expect(try String(contentsOfFile: path, encoding: .utf8).contains("print(missingValue)"))

            arguments["codeSnippet"] = """
            let url = Bundle.module.url(forResource: "Probe", withExtension: "txt")
            print(readLine() ?? String(value + dependencyValue), url?.lastPathComponent ?? "missing", marker?.lastPathComponent ?? "missing")
            """
            let snippet = try await client.callTool("RunCodeSnippet", arguments: arguments)
            #expect(!snippet.isError)
            #expect(snippet.structuredContent?["executionResults"] == .string("42 Probe.txt Dependency.txt\n"), "\(snippet.text)")
            #expect(try String(contentsOf: source, encoding: .utf8) == contents)
            let switched = try await client.callTool("XcodeSwitchScheme", arguments: [
                "workspaceIdentifier": .string(manifest.path), "schemeName": "Script",
            ])
            try #require(!switched.isError)
            arguments["sourceFilePath"] = "PackageWorkspaceProbe/Sources/Script/Tool.swift"
            arguments["purpose"] = "Read a script global from a single-file executable"
            arguments["codeSnippet"] = "print(answer, #fileID)"
            let scriptResult = try await client.callTool("RunCodeSnippet", arguments: arguments)
            #expect(scriptResult.structuredContent?["executionResults"] == .string("42 Script/Tool.swift\n"), "\(scriptResult.text)")
            await client.close()
        } catch {
            await client.close()
            throw error
        }
    }

    @Test func snippetKeepsItsDestinationWhenXcodeRegeneratesTheScheme() async throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SnippetFramework-\(UUID())", isDirectory: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent("Fixtures/PreviewVerifier/Framework"), to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("StandalonePreviewFramework.xcodeproj")
        let settings = project.appendingPathComponent("project.pbxproj")
        let original = try String(contentsOf: settings, encoding: .utf8)
            .replacingOccurrences(of: "SWIFT_ACTIVE_COMPILATION_CONDITIONS =",
                with: """
                COMPILATION_CACHE_ENABLE_CACHING = YES;
                SWIFT_ENABLE_EXPLICIT_MODULES = YES;
                SWIFT_SYSTEM_INCLUDE_PATHS = "$(SRCROOT)/Headers-$(SWIFT_ENABLE_EXPLICIT_MODULES)";
                SWIFT_ACTIVE_COMPILATION_CONDITIONS =
                """)
            .replacingOccurrences(of: "SWIFT_VERSION = 6.0;", with: """
                LANGUAGE_YES = 6.0;
                LANGUAGE_NO = 5.0;
                SWIFT_VERSION = "$(LANGUAGE_$(SWIFT_ENABLE_EXPLICIT_MODULES))";
                """)
        try original.write(to: settings, atomically: true, encoding: .utf8)
        let headers = directory.appendingPathComponent("Headers-YES")
        try FileManager.default.createDirectory(at: headers, withIntermediateDirectories: false)
        try Data(#"module Answer { header "Answer.h" export * }"#.utf8).write(to: headers.appendingPathComponent("module.modulemap"))
        let header = headers.appendingPathComponent("Answer.h")
        func saveAnswer(_ value: Int) throws {
            try Data("static inline int answer(void) { return \(value); }".utf8).write(to: header)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 0)], ofItemAtPath: header.path)
        }
        try saveAnswer(42)
        let client = try await XcodeMCP(configuration: .init(transport: .nativeHost(), requestTimeout: .seconds(120)))
        do {
            let opened = try await client.callTool("XcodeOpenWorkspace", arguments: ["path": .string(project.path)])
            let identifier = try #require(opened.structuredContent?["workspaceIdentifier"])
            let selection = try await client.callTool("XcodeSwitchRunDestination", arguments: [
                "workspaceIdentifier": identifier, "displayTitle": "My Mac",
            ])
            try #require(!selection.isError)
            let arguments: [String: MCPJSONValue] = [
                "workspaceIdentifier": identifier,
                "sourceFilePath": "StandalonePreviewFramework/StandalonePreviewFramework/FrameworkResourcePreview.swift",
                "purpose": "Check the saved build conditions in the framework's generated scheme",
                "codeSnippet": """
                import Answer
                #if swift(<6.0)
                #error("The framework uses Swift 6")
                #elseif CHANGED
                print("changed")
                #else
                print(Bundle(for: FrameworkResourceToken.self).bundleIdentifier ?? "missing", answer())
                #endif
                """,
            ]
            let first = try await client.callTool("RunCodeSnippet", arguments: arguments)
            #expect(first.structuredContent?["executionResults"] == .string("dev.xcodemcp.previewfixture.StandalonePreviewFramework 42\n"), "\(first.text)")
            try saveAnswer(17)
            let edited = try await client.callTool("RunCodeSnippet", arguments: arguments)
            #expect(edited.structuredContent?["executionResults"] == .string("dev.xcodemcp.previewfixture.StandalonePreviewFramework 17\n"), "\(edited.text)")
            try original.replacingOccurrences(of: "DEBUG $(inherited)", with: "DEBUG CHANGED $(inherited)")
                .write(to: settings, atomically: true, encoding: .utf8)
            let updated = try await client.callTool("RunCodeSnippet", arguments: arguments)
            #expect(updated.structuredContent?["executionResults"] == .string("changed\n"), "\(updated.text)")
            await client.close()
        } catch {
            await client.close()
            throw error
        }
    }

    @Test func standaloneHostDoesNotAdoptAnotherDestinationAfterASave() async throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Destination-\(UUID())", isDirectory: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent("Fixtures/PreviewVerifier/Platform"), to: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("PlatformPreviewFixture.xcodeproj")
        try FileManager.default.removeItem(at: project.appendingPathComponent("xcshareddata"))
        let settings = project.appendingPathComponent("project.pbxproj")
        let original = try String(contentsOf: settings, encoding: .utf8)
        let client = try await XcodeMCP(configuration: .init(transport: .nativeHost(), requestTimeout: .seconds(120)))
        do {
            let opened = try await client.callTool("XcodeOpenWorkspace", arguments: ["path": .string(project.path)])
            let identifier = try #require(opened.structuredContent?["workspaceIdentifier"])
            let scheme = try await client.callTool("XcodeSwitchScheme", arguments: [
                "workspaceIdentifier": identifier, "schemeName": "CatalystPreviewFixture",
            ])
            try #require(!scheme.isError)
            let catalyst: [String: MCPJSONValue] = ["workspaceIdentifier": identifier, "displayTitle": "My Mac (Mac Catalyst)"]
            let selected = try await client.callTool("XcodeSwitchRunDestination", arguments: catalyst)
            try #require(!selected.isError)
            try original.replacingOccurrences(of: "SUPPORTS_MACCATALYST = YES;", with: "SUPPORTS_MACCATALYST = NO;")
                .replacingOccurrences(of: "iphoneos iphonesimulator macosx", with: "iphoneos iphonesimulator")
                .write(to: settings, atomically: true, encoding: .utf8)
            let unavailable = try await client.callTool("XcodeListTargets", arguments: ["workspaceIdentifier": identifier])
            #expect(unavailable.isError)
            #expect(unavailable.text.contains("My Mac (Mac Catalyst)"))
            try original.write(to: settings, atomically: true, encoding: .utf8)
            let recovered = try await client.callTool("XcodeListRunDestinations", arguments: ["workspaceIdentifier": identifier])
            #expect(recovered.structuredContent?["activeDestinationDisplayTitle"] == catalyst["displayTitle"])
            await client.close()
        } catch {
            await client.close()
            throw error
        }
    }

    @Test func standaloneHostProvidesTheDynamicCatalogAndClosesCleanly() async throws {
        let client = try await XcodeMCP(configuration: .init(transport: .nativeHost(), requestTimeout: .seconds(120)))
        do {
            let tools = try await client.listTools()
            #expect(tools.contains { $0.name == "DocumentationSearch" })
            #expect(tools.contains { $0.name == "XcodeOpenWorkspace" })
            let workspaces = try await client.callTool("XcodeListWorkspaces")
            #expect(!workspaces.isError)
            let documents = try await client.callTool("DocumentationSearch", arguments: ["query": "SwiftUI NavigationStack"])
            #expect(!documents.isError)
            for name in ["XcodeListWindows", "XcodeMessageSend", "GetTopCrashIssues", "GetCrashIssueLogs"] {
                #expect(!tools.contains { $0.name == name })
            }
            await client.close()
        } catch {
            await client.close()
            throw error
        }
    }

    @Test func installedServerPublishesTheNativeCatalogWithoutServiceSetup() async throws {
        let server = XcodeMCPServer(configuration: .init(bindAddress: .localhost(port: 0),
            discovery: .disabled))
        let endpoint = try await server.start()
        do {
            let client = try await XcodeMCP(configuration: .init(transport: .server(at: endpoint.url), requestTimeout: .seconds(120)))
            do {
                let tools = try await client.listTools()
                #expect(tools.contains { $0.name == "XcodeOpenWorkspace" })
                for name in ["XcodeListWindows", "GetTopCrashIssues", "GetCrashIssueLogs"] {
                    #expect(tools.contains { $0.name == name })
                }
                if let messages = tools.first(where: { $0.name == "XcodeMessageSend" }) {
                    let input = try #require(messages.inputSchema)
                    #expect(input["properties"]?["workspaceIdentifier"] == nil)
                    #expect(input["required"]?.arrayValue?.contains("tabIdentifier") == true)
                }
                #expect(tools.contains { $0.name == "DocumentationSearch" })
                let documents = try await client.callTool("DocumentationSearch", arguments: ["query": "SwiftUI NavigationStack"])
                #expect(!documents.isError)
                await client.close()
            } catch {
                await client.close()
                throw error
            }
            try await server.shutdown()
            try await server.shutdown()
            let stopped = await server.snapshot()
            #expect(stopped.phase == .stopped)
        } catch {
            do { try await server.shutdown() }
            catch let cleanupError {
                Issue.record("Server cleanup also failed: \(cleanupError)")
            }
            throw error
        }
    }
}
