import Foundation
import Testing
import XcodeMCPWire
@testable import XcodeMCPNativeRuntime

@Suite
@MainActor
struct NativePreviewToolTests {
    private func previewInstallation() async throws -> NativeXcodeInstallation {
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return try NativeXcodeInstallation(developerDirectory: URL(filePath: developer))
    }

    @Test(arguments: [false, true])
    func snippetUsesTheSelectedFileWithoutRunningTheAppOrOverwritingItsProducts(script: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Snippet \(UUID())")
        let session = NativePreviewSession(directory: root, artifactsRoot: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let compilerDirectory = root.appendingPathComponent("Swift Inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: compilerDirectory, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("App.swift")
        let original = "fileprivate let base = 40\n" + (script ? """
        #sourceLocation(file: "Generated Imports.swift", line: 100)
        fileprivate import Foundation
        public import Dispatch
        import Excluded
        #if OTHER_BUILD
        import AppKit
        #endif
        #sourceLocation()
        struct _Concurrency {}
        @available(macOS 10.0, *) public typealias Queue = DispatchQueue
        @_silgen_name("base") fileprivate func linkedBase() -> Int32
        """ : """
        #if os(iOS)
        private import Foundation
        #else
        internal import Foundation
        #endif
        @_implementationOnly import CoreFoundation
        struct MainActor {}
        struct Task {}
        struct Swift {}
        struct Darwin {}
        struct CoreFoundation {}
        private func title() -> String { String(localized: "snippet.title") }
        @_cdecl("sourceValue") func sourceValue() -> Int32 { Int32(App.addition) }
        @_silgen_name("aliasedValue") func aliasValue() -> Int32
        @_silgen_name("selectedValue") func selectedValue() -> Int32
        @_silgen_name("linkedValue") func linkedValue() -> Int32
        @main struct App {
            static let addition: Increment = 2
            static func main() { print("app entry point") }
        }
        """)
        let main = compilerDirectory.appendingPathComponent("main.swift")
        let helper = root.appendingPathComponent("Helper.swift")
        try original.write(to: source, atomically: true, encoding: .utf8)
        let object = root.appendingPathComponent(script ? "App-1.o" : "App.o")
        let diagnostics = root.appendingPathComponent("App.dia")
        let module = root.appendingPathComponent("App.swiftmodule")
        let dependenciesFile = root.appendingPathComponent("App.d")
        let references = root.appendingPathComponent("App.swiftdeps")
        let optimizationRecord = root.appendingPathComponent("App.opt.yaml")
        let strings = root.appendingPathComponent("App.stringsdata")
        let overlay = root.appendingPathComponent("App.json")
        let remap = ["type": "directory-remap", "name": "/^source", "external-contents": root.path]
        let overlayData = try JSONSerialization.data(withJSONObject: ["version": 0, "roots": [remap]])
        try overlayData.write(to: overlay)
        let app = root.appendingPathComponent("App.app")
        let product = script ? root.appendingPathComponent("Tool") : app.appendingPathComponent("Contents/MacOS/App")
        try FileManager.default.createDirectory(at: product.deletingLastPathComponent(), withIntermediateDirectories: true)
        let info = root.appendingPathComponent(script ? "Tool Info.plist" : "App.app/Contents/Info.plist")
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.App",
            "CFBundleExecutable": product.lastPathComponent, "CFBundlePackageType": "APPL"], format: .xml, options: 0)
            .write(to: info)
        var objects: [(file: URL, sources: Set<URL>)] = [(object, [source])]
        if script { objects.append((root.appendingPathComponent("main.o"), [main])) }
        let thinLink = root.appendingPathComponent("Thin Link.bc")
        let notes = root.appendingPathComponent("Generated.gcno")
        let counts = root.appendingPathComponent("Registration.gcda")
        let records = root.appendingPathComponent("Link Records")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let stackUsage = root.appendingPathComponent("App.su")
        let products = objects.map(\.file) + [diagnostics, module, dependenciesFile, references, optimizationRecord, strings, product, thinLink, notes, stackUsage]
        for file in products { try Data("original".utf8).write(to: file) }
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", script ? "swift-frontend" : "swiftc"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let installation = try await previewInstallation()
        let clang = ["--sdk", "macosx", "clang", "-target", NativePreviewPlatform.macOS.triple]
        let primary = "/^source/App.swift"
        var inputs: [String]
        var link = ["clang", object.path, "-rdynamic"]
        var dependencies: [NativePreviewBuild.Target] = []
        let expression: String
        let support = root.appendingPathComponent("Private/libSupport.dylib")
        let neighbor = root.appendingPathComponent("Additional Libraries/libNeighbor.dylib")
        let implementation = root.appendingPathComponent("Link Bridge.c")
        let bridgeSource = Data("int bridgeValue() { return 42; }".utf8)
        if script {
            try await compilePreviewLibrary(at: neighbor, platform: .macOS,
                installName: "@executable_path/Additional Libraries/libNeighbor.dylib")
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", neighbor.path])
        }
        try await compilePreviewLibrary(at: support, platform: .macOS,
            installName: script ? "@rpath/libSupport.dylib" : "@loader_path/Private/libSupport.dylib",
            libraries: script ? [neighbor] : [])
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", support.path])
        if script {
            let generated = root.appendingPathComponent("Client's Generated.swift")
            let extra = root.appendingPathComponent("Extra.swift")
            let bridge = root.appendingPathComponent("Link Bridge.h")
            try Data("#if LINK_BRIDGE\nint bridgeValue(void);\n#endif".utf8).write(to: bridge)
            try """
            -DLINK_BRIDGE=1
            -Xclang -dump-minimization-hints="<CFGDIR>/Link Records/Bridge.json"
            """.write(to: root.appendingPathComponent("Bridge.cfg"), atomically: true, encoding: .utf8)
            try bridgeSource.write(to: implementation)
            try """
            @_cdecl("generated_value") public func linkedValue() -> Int32 {
            #if LINK_SETTING
                #fileID.hasPrefix("Tool/") ? extraValue() : 13
            #else
                13
            #endif
            }
            """.write(to: generated, atomically: true, encoding: .utf8)
            try "func extraValue() -> Int32 { bridgeValue() }".write(to: extra, atomically: true, encoding: .utf8)
            link = ["swiftc", object.path, "-target", NativePreviewPlatform.macOS.triple, "-sdk", sdk, "-parse-as-library",
                "-Xlinker", "-stack_size", "-Xlinker", "0x2000000",
                "-explicit-module-build", "-module-cache-path", records.path, "-driver-force-response-files", "-explicit-auto-linking",
                "-Xfrontend", "-Xllvm", "-Xfrontend", "-save-ir=" + records.appendingPathComponent("Link.ll").path,
                "-import-objc-header", bridge.path, "-Xclang-linker", implementation.path, "-l", "stdc++",
                "-Xclang-linker", "-Wstrict-prototypes", "-Xclang-linker", "-Xclang=-fixit-recompile",
                "-Xclang-linker", "-fsanitize-coverage=trace-pc-guard",
                "-Xclang-linker", "-flto=thin", "-Xclang-linker", "-fthin-link-bitcode=" + thinLink.path,
                "-Xcc", "-Xclang=-header-include-file", "-Xcc", "-Xclang=" + strings.path,
                "-Xfrontend", "-Xcc", "-Xfrontend", "--config=./Bridge.cfg",
                "-D", "LINK_SETTING", generated.path, extra.lastPathComponent, "-link-objc-runtime", "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                "-Xlinker", "__info_plist", "-Xlinker", info.lastPathComponent, "-o", product.path]
            try """
            #!/usr/bin/swift
            #sourceLocation(file: "Generated.swift", line: 100)
            let initial = makeValue()
            var addition = initial
            let derived = addition
            #sourceLocation()
            """.write(to: main, atomically: true, encoding: .utf8)
            try """
            private import Foundation
            import _Concurrency
            @MainActor func makeValue() -> Int { 2 }
            @MainActor func indirect() -> Int { derived }
            func constant() -> Int { 2 }
            nonisolated func readConstant() -> Int { constant() }
            """.write(to: helper, atomically: true, encoding: .utf8)
            let caller = root.appendingPathComponent("Helper.o")
            try await previewBinaryOutput(compiler, ["-frontend", "-c", "-module-name", "App", "-target",
                NativePreviewPlatform.macOS.triple, "-sdk", sdk, main.path, "-primary-file", helper.path, "-o", caller.path])
            objects.append((caller, [helper]))
            expression = "indirect() + Int(linkedBase())"
            let fileList = compilerDirectory.appendingPathComponent("Source Files.SwiftFileList")
            try "\(primary)\nmain.swift\n/^source/Helper.swift\n"
                .write(to: fileList, atomically: true, encoding: .utf8)
            try primary.write(to: compilerDirectory.appendingPathComponent("Primary"), atomically: true, encoding: .utf8)
            try object.path.write(to: compilerDirectory.appendingPathComponent("Outputs"), atomically: true, encoding: .utf8)
            inputs = ["-swift-version", "6", "-require-explicit-availability=error", "-warnings-as-errors",
                "-disable-implicit-concurrency-module-import", "-disable-autolink-framework", "AppKit",
                "-F", root.path, "-import-module", "Excluded", "-disable-autolink-framework", "Excluded",
                "-disable-autolink-library", "sqlite3",
                "-enable-upcoming-feature", "InternalImportsByDefault", "-filelist", fileList.lastPathComponent,
                "-primary-filelist", "Primary", "-output-filelist", "Outputs"]
            let base = root.appendingPathComponent("Base.c")
            try """
            #include <pthread.h>
            extern int preview_fixture_value(void), generated_value(void);
            int base(void) {
                if (pthread_get_stacksize_np(pthread_self()) != 0x2000000) return -1;
                return preview_fixture_value() + generated_value() - 42;
            }
            """.write(to: base, atomically: true, encoding: .utf8)
            let autolink = ["-c", base.path, "-fsanitize-coverage=trace-pc-guard",
                            "-Xclang", "--linker-option=-lSupport", "-Xclang", "--linker-option=-lSecondBase"]
            for (name, options) in [("Base", autolink), ("Merged", ["-r", "-nostdlib", root.appendingPathComponent("Base.o").path])] {
                let command = ["clang", "-target", NativePreviewPlatform.macOS.triple] + options + ["-o", root.appendingPathComponent(name + ".o").path]
                try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + command)
                dependencies.append(.init(moduleName: name, buildableName: name, sdkRoot: "macosx", sdkVariant: nil,
                    architecture: "arm64", linkCommandLine: command, linkerWorkingDirectory: root.path,
                    objects: [], debugDylibEnabled: false, isRunnable: false,
                    compilerCommand: .init(arguments: name == "Base" ? ["clang", "-L", support.deletingLastPathComponent().path] : [],
                        workingDirectory: root)))
            }
            // Neither the inactive import nor the excluded library should load a second copy of base().
            let framework = root.appendingPathComponent("Excluded.framework")
            let modules = framework.appendingPathComponent("Modules")
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try Data(#"framework module Excluded { link framework "Excluded" }"#.utf8)
                .write(to: modules.appendingPathComponent("module.modulemap"))
            try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", "-o",
                framework.appendingPathComponent("Excluded").path, root.appendingPathComponent("Base.o").path])
            try FileManager.default.copyItem(at: framework.appendingPathComponent("Excluded"),
                                             to: root.appendingPathComponent("libSecondBase.a"))
            link += ["-Xlinker", "-all_load", "-L", root.path,
                     "-Xlinker", "-ignore_auto_link_library", "-Xlinker", "SecondBase",
                     "-Xlinker", "-ignore_auto_link_library", "-Xlinker", "swift_Concurrency"]
        } else {
            dependencies.append(.init(moduleName: nil, buildableName: "Support", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "-dynamiclib", "-o", support.path],
                linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false))
            let vendor = root.appendingPathComponent("Vendor")
            let library = vendor.appendingPathComponent("Marker.framework/Marker")
            try FileManager.default.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
            let embedded = app.appendingPathComponent("Contents/Frameworks/Marker.framework/Marker")
            let inner = embedded.deletingLastPathComponent().appendingPathComponent("libInner.dylib")
            try FileManager.default.createDirectory(at: inner.deletingLastPathComponent(), withIntermediateDirectories: true)
            let marker = root.appendingPathComponent("Marker.c")
            try #"const char *inner(void) { return "42"; }"#.write(to: marker, atomically: true, encoding: .utf8)
            try await previewBinaryOutput("/usr/bin/xcrun", clang + ["-dynamiclib",
                "-install_name", "@loader_path/libInner.dylib", marker.path, "-o", inner.path])
            try "const char *inner(void); const char *marker(void) { return inner(); }".write(to: marker, atomically: true, encoding: .utf8)
            try await previewBinaryOutput("/usr/bin/xcrun", clang + ["-dynamiclib",
                "-install_name", "@executable_path/../Frameworks/Marker.framework/Marker", marker.path, inner.path, "-o", library.path])
            try FileManager.default.copyItem(at: library, to: embedded)
            let other = root.appendingPathComponent("Marker.framework/Marker")
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: support, to: other)
            let code = root.appendingPathComponent("Registration.mm")
            let member = root.appendingPathComponent("Registration.o")
            let archive = root.appendingPathComponent("Registration.library")
            try """
            #import <Foundation/Foundation.h>
            #include <string>
            extern "C" const char *marker(void);
            extern "C" int preview_fixture_value(void);
            extern "C" void unavailable(void);
            extern "C" int pluginEntry(void) { return 42; }
            extern "C" int privateEntry(void) { return 11; }
            __attribute__((visibility("hidden"))) void unused() { unavailable(); }
            @interface SnippetRegistration : NSObject @end
            @implementation SnippetRegistration
            + (int)value { return std::stoi(marker()) + preview_fixture_value(); }
            @end
            """.write(to: code, atomically: true, encoding: .utf8)
            try await previewBinaryOutput("/usr/bin/xcrun", clang + ["-fprofile-arcs", "-Xclang", "-coverage-data-file=" + counts.path,
                "-c", code.path, "-o", member.path])
            try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", member.path, "-o", archive.path])
            for (name, value) in [("First", 0), ("First_debug", 13), ("Second", 10)] {
                let library = vendor.appendingPathComponent("lib\(name).a")
                let object = library.deletingPathExtension().appendingPathExtension("o")
                try "int selectedValue(void) { return \(value); }".write(to: marker, atomically: true, encoding: .utf8)
                try await previewBinaryOutput("/usr/bin/xcrun", clang + ["-c", marker.path, "-o", object.path])
                try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", object.path, "-o", library.path])
            }
            let helperObject = root.appendingPathComponent("Helper.o")
            let prior = "private import Dispatch\ntypealias Increment = Int\nfunc revision() -> Int { 41 }"
            try prior.write(to: helper, atomically: true, encoding: .utf8)
            try await previewBinaryOutput(compiler, ["-sdk", sdk, "-parse-as-library", "-module-name", "App",
                "-c", helper.path, "-o", helperObject.path])
            objects.append((helperObject, [helper]))
            link.append(helperObject.path)
            // A save after the build must not leave the previous implementation linked.
            try prior.replacingOccurrences(of: "41", with: "42").write(to: helper, atomically: true, encoding: .utf8)
            inputs = ["-swift-version", "6", "-parse-as-library", "-warnings-as-errors", "-color-diagnostics", "-disable-implicit-concurrency-module-import",
                "-disable-all-autolinking", "-disable-autolink-frameworks",
                "-enable-experimental-feature", "CheckImplementationOnly",
                "-sanitize=address", "-F", root.path, "/^source/Helper.swift", "-primary-file", primary, "-o", object.path]
            let flags = root.appendingPathComponent("Link Flags.rsp")
            let literal = root.appendingPathComponent("Libraries.LinkFileList")
            try Data("\(vendor.path)/libFirst.a\n".utf8).write(to: literal)
            try """
            "\(archive.path)" -needed_framework Marker
            -possible_library "\(root.path)/Absent.a"
            -image_suffix _debug -L "\(vendor.path)" -filelist "\(literal.path)" -lSecond
            -alias _sourceValue _aliasedValue -dead_strip -unexported_symbol _privateEntry
            -init _registerValue -rename_section __VALUES __input __CONFIG __table -rename_segment __CONFIG __APP
            """.write(to: flags, atomically: true, encoding: .utf8)
            try #""-Wl,@Link Flags.rsp" -o "\#(product.path)""#.write(to: root.appendingPathComponent("Outer.rsp"), atomically: true, encoding: .utf8)
            let generated = root.appendingPathComponent("Generated Link.mm")
            try """
            @import Darwin;
            #include <mach-o/getsect.h>
            #include <mach-o/ldsyms.h>
            __asm__(".secure_log_unique \\"fixture\\"");
            __attribute__((used,section("__VALUES,__input"))) int value;
            extern "C" void registerValue() { value = LINK_SETTING; }
            extern "C" int linkedValue() {
                unsigned long size = 0;
                return getsectiondata(&_mh_execute_header, "__APP", "__table", &size) ? value : -1;
            }
            """.write(to: generated, atomically: true, encoding: .utf8)
            link += ["-u_OBJC_CLASS_$_SnippetRegistration", "-iframework", vendor.path,
                     "-Xarch_arm64", "-force-lPlugin",
                     "-fmodules", "-fcxx-modules", "-fmodules-cache-path=" + records.path,
                     "-Xclang", "-as-secure-log-file", "-Xclang", records.appendingPathComponent("Assembly.log").path,
                     "-Wp,-dependency-file," + dependenciesFile.path + ",-MT,Link",
                     "--emit-source-metadata=" + records.appendingPathComponent("Source.json").path,
                     "-Xclang", "-emit-symbol-graph", "-Xclang", "--symbol-graph-dir=" + records.path,
                     "-gen-cdb-fragment-path", records.path,
                     "-Wp,-mllvm,-stack-usage-file,-DLINK_SETTING=7",
                     "-Xclang", "-mllvm", "-Xclang", records.appendingPathComponent("Link.su").path,
                     "-MMD", "-MF", dependenciesFile.path,
                     "-MJ", references.path, "--serialize-diagnostics", diagnostics.path, "-ftime-trace=" + optimizationRecord.path,
                     "-Xclang", "-header-include-file", "-Xclang", strings.path,
                     "-Xclang", "-dump-minimization-hints=" + records.appendingPathComponent("Clang.json").path,
                     "-fprofile-arcs", "-ftest-coverage", "-Xclang", "-coverage-notes-file=" + notes.path,
                     "-fno-integrated-as", generated.path, "-lstdc++", "@Outer.rsp"]
            expression = #"NSClassFromString("SnippetRegistration") == nil || revision() != 42 ? 0 : Int(aliasValue() + selectedValue() + linkedValue() - 7)"#
        }
        try #""@Output Flags.rsp""#.write(to: compilerDirectory.appendingPathComponent("Compile.rsp"), atomically: true, encoding: .utf8)
        let separator = script ? "=" : " "
        try """
        -emit-dependencies-path "\(dependenciesFile.path)" -serialize-diagnostics-path\(separator)"\(diagnostics.path)"
        -emit-module-path="\(module.path)"
        """.write(to: compilerDirectory.appendingPathComponent("Output Flags.rsp"), atomically: true, encoding: .utf8)
        if script {
            inputs += ["-module-cache-path", records.path]
            inputs += ["-Xcc", "-index-unit-output-path", "-Xcc", object.path]
        } else {
            inputs += ["-Xcc", "-Qunused-arguments", "-Xcc", "-Xarch_x86_64", "-Xcc", "-Xclang", "-Xcc", "-Xarch_arm64",
                       "-Xcc", "-fmodules-cache-path=" + records.path, "-Xcc", "-I", "-Xcc", root.path]
            try """
            -Xclang -header-include-file -Xclang "<CFGDIR>/../Link Records/Headers.txt"
            """.write(to: compilerDirectory.appendingPathComponent("Header.cfg"), atomically: true, encoding: .utf8)
            inputs += ["-Xcc", "--config", "-Xcc", "./Header.cfg"]
        }
        var target = NativePreviewBuild.Target(moduleName: "App", buildableName: "App", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: link,
            linkerWorkingDirectory: root.path, objects: objects,
            debugDylibEnabled: false, isRunnable: true, compilerCommand: .init(arguments: [compiler, "-frontend", "-c"] + inputs + [
                "-cache-replay-prefix-map", "/^source", root.path,
                "-target", NativePreviewPlatform.macOS.triple, "-sdk", sdk, "-module-name", "App",
                "-disable-implicit-swift-modules", "-Xcc", "-fno-implicit-modules", "-Xcc", "-fno-implicit-module-maps",
                "-Xllvm", "-stack-usage-file=" + stackUsage.path,
                "-Xllvm", "-opt-bisect-limit=0", "-Xllvm", "-opt-bisect-print-ir-path=" + records.appendingPathComponent("App.ll").path,
                "-Xcc", "-Xclang", "-Xcc", "-header-include-file", "-Xcc", "-Xclang", "-Xcc", references.path,
                "-Xcc", "-Xclang", "-Xcc", "-module-dependency-dir", "-Xcc", "-Xclang", "-Xcc", records.path,
                "-Xcc", "-Xclang", "-Xcc", "-dump-minimization-hints=" + records.appendingPathComponent("Swift.json").path,
                "@Compile.rsp", "-emit-reference-dependencies-path", references.path,
                "-save-optimization-record-path", optimizationRecord.path,
                "-emit-localized-strings", "-emit-localized-strings-path", root.path,
                "-vfsoverlay", overlay.path], workingDirectory: compilerDirectory),
            enableAddressSanitizer: !script, dependencies: dependencies)
        try await target.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        if script {
            let invalid = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: "App.swift",
                codeSnippet: "import Foundation; import struct Foundation.Missing", purpose: "Locate an invalid import", timeout: nil)
            let failure = await #expect(throws: NativeRuntimeError.self) {
                try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                    let process = NativePreviewProcess(installation: installation, artifacts: directory)
                    _ = try await invalid.build(source: source, selection: .init(source: target, host: target),
                        platform: .macOS, directory: directory, session: session, process: process)
                }
            }
            #expect(String(describing: try #require(failure)).hasPrefix("codeSnippet:1:34: error:"))
        }
        let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: "App.swift",
            codeSnippet: """
            #if os(macOS)
            import class AppKit.NSApplication
            #sourceLocation(file: "Snippet.swift", line: 70)
            import Dispatch
            #sourceLocation()
            import CoreFoundation
            import SQLite3
            import struct Foundation.URL; await _Concurrency::Task.yield()
            CFRunLoopStop(CFRunLoopGetMain())
            try await _Concurrency::Task.sleep(for: .milliseconds(10))
            #else
            import Excluded
            import UIKit
            #endif
            print(#filePath, base + (\(expression)), URL.self, "import NotAModule", Bundle.main.bundleIdentifier ?? "missing",
                  NSApplication.self, sqlite3_libversion_number() > 0)
            """, purpose: "Read a file-private value", timeout: nil)
        let output = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
            var environment = ProcessInfo.processInfo.environment
            environment["AS_SECURE_LOG_FILE"] = records.appendingPathComponent("Driver.log").path
            let process = NativePreviewProcess(installation: installation, artifacts: directory, baseEnvironment: environment)
            let program = try await snippet.build(source: source, selection: .init(source: target, host: target),
                platform: .macOS, directory: directory, session: session, process: process)
            if !script {
                let symbols = try await process.xcrun(["nm", "-gUj", program.executable.path]).split(whereSeparator: \.isNewline)
                #expect(symbols.contains("_pluginEntry"))
                #expect(!symbols.contains("_privateEntry"))
            }
            return try await process.run(program.executable.path, [], environment: program.environment, directory: directory)
        }
        #expect(output == "\(primary) 42 URL import NotAModule dev.lynnswap.App NSApplication true\n")
        #expect(try String(contentsOf: source, encoding: .utf8) == original)
        if script { #expect(try Data(contentsOf: implementation) == bridgeSource) }
        #expect(try Data(contentsOf: overlay) == overlayData)
        #expect(!FileManager.default.fileExists(atPath: counts.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: records.path).isEmpty)
        for file in products {
            #expect(try Data(contentsOf: file) == Data("original".utf8), "\(file.lastPathComponent)")
        }
    }

    @Test(arguments: [false, true])
    func snippetCanCallTheBundleLoaderWithoutRunningItsMain(explicitClient: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = NativePreviewSession(directory: root, artifactsRoot: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = try await previewInstallation()
        let process = linkProcess(installation: installation, artifacts: root)
        let sdk = try await process.xcrun(["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let frontend = try await process.xcrun(["--find", "swift-frontend"]).trimmingCharacters(in: .whitespacesAndNewlines)
        func executable(_ name: String, wrapper: String, marker: String) throws -> URL {
            guard explicitClient else { return root.appendingPathComponent(name) }
            let contents = root.appendingPathComponent("\(name).\(wrapper)/Contents")
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: false)
            let info = ["CFBundleIdentifier": "example." + name, "CFBundleExecutable": name,
                        "CFBundlePackageType": wrapper == "app" ? "APPL" : "BNDL"]
            try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
            try Data(marker.utf8).write(to: contents.appendingPathComponent("Resources/Marker.txt"))
            return contents.appendingPathComponent("MacOS/" + name)
        }
        let loader = try executable("Loader", wrapper: "app", marker: "host")
        let code = root.appendingPathComponent("Loader.c")
        let object = root.appendingPathComponent("Loader.o")
        let contents = root.appendingPathComponent("Value.bin")
        try Data([40]).write(to: contents)
        try Data("""
        extern const unsigned char value[] __asm("section$start$__TEXT$__fixture");
        int host_value(void) { return value[0]; }
        int main(void) { return 1; }
        """.utf8).write(to: code)
        // A loader that first initializes ASan inside dlopen aborts before running the snippet.
        let clang = ["clang", "-target", NativePreviewPlatform.macOS.triple] + (explicitClient ? ["-fsanitize=address"] : [])
        _ = try await process.xcrun(["--sdk", "macosx"] + clang + ["-c", code.path, "-o", object.path])
        let link = clang + [object.path, "-Wl,-sectcreate,__TEXT,__fixture," + contents.path, "-o", loader.path]
        _ = try await process.xcrun(["--sdk", "macosx"] + link)
        try FileManager.default.removeItem(at: contents)
        let host = NativePreviewBuild.Target(moduleName: "Loader", buildableName: "Loader", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: link, linkerWorkingDirectory: root.path,
            objects: [(object, [code])], debugDylibEnabled: false, isRunnable: true)
        let declarations = root.appendingPathComponent("Declarations.swift")
        try Data("""
        @_silgen_name("host_value") func loaded() -> Int32
        @_silgen_name("preview_fixture_value") func increment() -> Int32
        """.utf8).write(to: declarations)
        let source = root.appendingPathComponent("Plugin.swift")
        try Data("""
        import Foundation
        @objc(PluginResourceToken) final class Token: NSObject {}
        public func value() -> Int32 { loaded() + increment() }
        """.utf8).write(to: source)
        let original = try Data(contentsOf: source)
        let plugin = try executable("Plugin", wrapper: "bundle", marker: "payload")
        let loaderPath = explicitClient ? root.appendingPathComponent("LoaderLink") : loader
        if explicitClient { try FileManager.default.createSymbolicLink(at: loaderPath, withDestinationURL: loader) }
        let client = explicitClient ? "Allowed" : plugin.lastPathComponent
        // The toolchain also ships libPlaygrounds. This target searches its own directory first.
        let library = root.appendingPathComponent("libPlaygrounds.dylib")
        try await compilePreviewLibrary(at: library, value: 2, platform: .macOS, installName: library.path, allowedClient: client)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", library.path])
        let member = root.appendingPathComponent("Plugin.o")
        let compile = [frontend, "-frontend", "-c", "-target", NativePreviewPlatform.macOS.triple, "-sdk", sdk,
                       "-module-name", "Plugin", "-parse-as-library", "-primary-file", source.path, "-o", member.path]
        _ = try await process.run(frontend, Array(compile.dropFirst()) + [declarations.path], directory: root)
        let bundle = clang + ["-bundle", "-Wl,-bundle_loader," + loaderPath.path, member.path,
                              "-L", root.path, "-lPlaygrounds", "-o", plugin.path]
            + (explicitClient ? ["-Wl,-client_name," + client, "-Wl,-unexported_symbol,_*,-dead_strip"] : [])
        _ = try await process.xcrun(["--sdk", "macosx"] + bundle)
        let input = explicitClient ? "/^src/Generated.swift" : "/^src/Declarations.swift"
        var command = compile + ["-verify-apply-fixes", input, "-cache-replay-prefix-map", "/^src", root.path]
        if explicitClient {
            try Data("typealias OldDeclaration = Int32".utf8).write(to: root.appendingPathComponent("Generated.swift"))
            let overlay = root.appendingPathComponent("Generated.json")
            let mapping = ["type": "file", "name": input, "external-contents": declarations.path]
            try JSONSerialization.data(withJSONObject: ["version": 0, "roots": [mapping]]).write(to: overlay)
            command += ["-vfsoverlay", overlay.path]
        }
        let target = NativePreviewBuild.Target(moduleName: "Plugin", buildableName: "Plugin", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: bundle, linkerWorkingDirectory: root.path,
            objects: [(member, [source])], debugDylibEnabled: false, isRunnable: false,
            compilerCommand: .init(arguments: command, workingDirectory: root))
        let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: source.lastPathComponent,
            codeSnippet: """
            for bundle in [Bundle(for: Token.self), Bundle.main] {
                if let url = bundle.url(forResource: "Marker", withExtension: "txt") {
                    print(bundle.bundleIdentifier ?? "missing", try String(contentsOf: url, encoding: .utf8))
                }
            }
            print(value()) // expected-warning {{do not rewrite the saved source}}
            """, purpose: "Read a plugin resource and call its loader", timeout: nil)
        let required = await #expect(throws: NativePipelineRequired.self) {
            try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                _ = try await snippet.build(source: source, selection: .init(source: target, host: target),
                    platform: .macOS, directory: directory, session: session, process: process)
            }
        }
        #expect(required?.reason?.contains(loader.lastPathComponent) == true)
        let output = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
            let program = try await snippet.build(source: source, selection: .init(source: target, host: target, dependencyTargets: [host]),
                platform: .macOS, directory: directory, session: session, process: process)
            return try await process.run(program.executable.path, [], environment: program.environment, directory: directory)
        }
        #expect(output == (explicitClient ? "example.Plugin payload\nexample.Loader host\n42\n" : "42\n"))
        #expect(try Data(contentsOf: source) == original)
    }

    @Test func previewResultMatchesTheAdvertisedOutputContract() {
        let result: JSONValue = .object([
            "previewSnapshotPath": .string("/preview.png"),
            "displayName": .string("Preview"), "errors": .array([]),
            "supportedLocalizations": .array([.string("en")]),
            "availableRenderDestinations": .array([.object(["identifier": .string("mac")])]),
            "supportedCanvasControlOverrides": .object(["groupItems": .array([])]),
            "supportedPreviewVariantOverrides": .object(["Color Scheme": .array([.string("Dark")])]),
        ])
        let current: JSONValue = .object(["properties": .object(["snapshot": .object([:])])])
        #expect(NativePreviewTool.formatResult(result, outputSchema: current) == .object([
            "snapshot": .object(["path": .string("/preview.png")]),
            "displayName": .string("Preview"), "errors": .array([]),
            "supportedOverrides": .object([
                "localizations": .array([.string("en")]),
                "renderDestinations": .array([.object(["identifier": .string("mac")])]),
                "canvasControls": .object(["groupItems": .array([])]),
                "previewVariants": .object(["Color Scheme": .array([.string("Dark")])]),
            ]),
        ]))
        #expect(NativePreviewTool.formatResult(result, outputSchema: .object([
            "properties": .object(["previewSnapshotPath": .object([:])]),
        ])) == result)
        #expect(NativePreviewTool.formatResult(result, outputSchema: nil) == result)
    }

    @Test func decodedDefaultsAndExplicitValuesDoNotRequireNativeGetters() throws {
        struct StoredDefault<Value> { var wrappedValue: Value }
        let fields: [String: Any] = [
            "_previewDefinitionIndexInFile": StoredDefault(wrappedValue: 7),
            "_previewVariantOverrides": StoredDefault(wrappedValue: ["Orientation": "Landscape"]),
            "_timeout": StoredDefault(wrappedValue: 123),
        ]
        let index: Int = try NativePreviewTool.decodedProperty("previewDefinitionIndexInFile", in: fields)
        let variants: [String: String] = try NativePreviewTool.decodedProperty("previewVariantOverrides", in: fields)
        let timeout: Int = try NativePreviewTool.decodedProperty("timeout", in: fields)
        #expect(index == 7)
        #expect(variants == ["Orientation": "Landscape"])
        #expect(timeout == 123)
        let defaults: [String: Any] = ["_index": StoredDefault(wrappedValue: 0),
                                       "_variants": StoredDefault(wrappedValue: [String: String]())]
        let first: Int = try NativePreviewTool.decodedProperty("index", in: defaults)
        let empty: [String: String] = try NativePreviewTool.decodedProperty("variants", in: defaults)
        #expect(first == 0)
        #expect(empty.isEmpty)
    }

    @Test func unsupportedDecodedStorageFallsBackInsteadOfGuessingDefaults() throws {
        #expect(throws: NativeRuntimeError.self) {
            let _: Int = try NativePreviewTool.decodedProperty("timeout", in: [:])
        }
        #expect(throws: NativeRuntimeError.self) {
            let _: Int = try NativePreviewTool.decodedProperty("timeout", in: ["_timeout": "invalid"])
        }
        let plain: Int = try NativePreviewTool.decodedProperty("timeout", in: ["timeout": 80])
        #expect(plain == 80)
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .catalyst])
    func sharedSourceUsesTheSelectedDestinationPlatform(platform: NativePreviewPlatform) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let targets = [NativePreviewPlatform.watchOS, .macOS, .iOS, .catalyst].map { candidate -> NativePreviewBuild.Target in
            let output = root.appendingPathComponent("\(candidate.rawValue).app/Preview.debug.dylib")
            let sdkVariant: String? = candidate == .catalyst ? "iosmac" : nil
            let isRunnable = candidate == .watchOS || candidate == .macOS
            return NativePreviewBuild.Target(moduleName: candidate.rawValue, buildableName: "\(candidate.rawValue).app",
                sdkRoot: candidate.sdk, sdkVariant: sdkVariant, architecture: "arm64",
                linkCommandLine: ["-o", output.path],
                linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])], debugDylibEnabled: true,
                isRunnable: isRunnable)
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: platform)
        #expect(selected.source.moduleName == platform.rawValue)
        #expect(selected.host.moduleName == platform.rawValue)
    }

    @Test func watchOnlySourceRequiresNativePipelineForAnIPhoneDestination() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("WatchView.swift")
        let watch = NativePreviewBuild.Target(moduleName: "Watch", buildableName: "Watch.app", sdkRoot: "watchsimulator",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", root.appendingPathComponent("Watch.app/Watch.debug.dylib").path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: true, isRunnable: true)
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewStaging.selectTarget([watch], source: source, platform: .iOS)
        }
    }

    @Test(arguments: [true, false])
    func sharedSourceUsesRunnableHost(sharedLibrary: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let library = root.appendingPathComponent("SharedPreview.o")
        let hosts = ["FirstApp", "RunnableApp"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path]
                    + (sharedLibrary ? [library.path] : []),
                linkerWorkingDirectory: nil, objects: sharedLibrary ? [] : [(source.appendingPathExtension("o"), Set([source]))],
                debugDylibEnabled: true, isRunnable: name == "RunnableApp")
        }
        let targets = hosts + (sharedLibrary ? [NativePreviewBuild.Target(moduleName: "SharedPreview",
            buildableName: "SharedPreview.o", sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", library.path], linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)] : [])
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.host.moduleName == "RunnableApp")
        #expect(selected.source.moduleName == (sharedLibrary ? "SharedPreview" : "RunnableApp"))
    }

    @Test func stagesMacProductInItsContentsLayout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let product = root.appendingPathComponent("Original.app")
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        for directory in [product.appendingPathComponent("Contents/MacOS"), product.appendingPathComponent("Contents/Resources"),
                          product.appendingPathComponent("Contents/Frameworks"), helper.appendingPathComponent("Frameworks")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let original: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.MacFixture", "CFBundleExecutable": "Original",
            "CFBundlePackageType": "APPL", "NSMainStoryboardFile": "Original", "LSMinimumSystemVersion": "15.0"]
        try PropertyListSerialization.data(fromPropertyList: original, format: .binary, options: 0)
            .write(to: product.appendingPathComponent("Contents/Info.plist"))
        try Data("original".utf8).write(to: product.appendingPathComponent("Contents/MacOS/Original"))
        try Data("resource".utf8).write(to: product.appendingPathComponent("Contents/Resources/Marker.txt"))
        try Data("renderer".utf8).write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))
        try Data("library".utf8).write(to: helper.appendingPathComponent("Frameworks/libPreview.dylib"))
        try NativePreviewStaging.prepareApp(product: product, helper: helper, app: app, platform: .macOS)
        let info = try #require(Bundle(url: app)?.infoDictionary)
        #expect(info["CFBundleIdentifier"] as? String == "dev.lynnswap.MacFixture")
        #expect(info["NSMainStoryboardFile"] == nil)
        #expect(info["UIApplicationSceneManifest"] == nil)
        #expect(info["LSMinimumSystemVersion"] as? String == "15.4")
        #expect(try Data(contentsOf: app.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer")) == Data("renderer".utf8))
        #expect(try Data(contentsOf: app.appendingPathComponent("Contents/Frameworks/libPreview.dylib")) == Data("library".utf8))
        #expect(try Data(contentsOf: app.appendingPathComponent("Contents/Resources/Marker.txt")) == Data("resource".utf8))
    }

    @Test func watchRendererRunsWithoutACompanionApp() {
        let original: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.WatchFixture",
            "WKCompanionAppBundleIdentifier": "dev.lynnswap.Companion", "WKRunsIndependentlyOfCompanionApp": true]
        let info = NativePreviewStaging.rendererInfo(original, platform: .watchOS)
        #expect(info["MinimumOSVersion"] as? String == "11.4")
        #expect(NativePreviewPlatform.watchOS.triple == "arm64-apple-watchos11.4-simulator")
        #expect(info["WKApplication"] as? Bool == true)
        #expect(info["WKWatchOnly"] as? Bool == true)
        #expect(info["WKCompanionAppBundleIdentifier"] == nil)
        #expect(info["WKRunsIndependentlyOfCompanionApp"] == nil)
        #expect(info["CFBundleIdentifier"] as? String == "dev.lynnswap.WatchFixture")
    }

    @Test func ambiguousHostsRequireNativePipeline() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let targets = ["FirstApp", "SecondApp"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
                debugDylibEnabled: true, isRunnable: false)
        }
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        }
    }

    @Test func sharedLibraryVariantsUseSupportedArchitecture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("PackageView.swift")
        let product = root.appendingPathComponent("FixturePackage.o")
        let targets = ["arm64", "x86_64"].flatMap { architecture in
            [NativePreviewBuild.Target(moduleName: "FixturePackage", buildableName: "FixturePackage.o",
                sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: architecture,
                linkCommandLine: ["-o", product.path], linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
                debugDylibEnabled: false, isRunnable: false),
             NativePreviewBuild.Target(moduleName: "FixtureHost", buildableName: "FixtureHost.app",
                sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: architecture,
                linkCommandLine: ["-o", root.appendingPathComponent("FixtureHost.app/FixtureHost.debug.dylib").path, product.path],
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: true)]
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.source.architecture == "arm64")
        #expect(selected.host.architecture == "arm64")
        let index = try NativePreviewBuild.snippetTargetIndex(in: targets, source: source, platform: .iOS, architecture: "arm64")
        #expect(targets[index].architecture == "arm64")
        let intel = try NativePreviewBuild.snippetTargetIndex(in: targets, source: source, platform: .iOS, architecture: "x86_64")
        let pair = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS, architecture: targets[intel].architecture)
        #expect(pair.source.architecture == "x86_64")
        #expect(pair.host.architecture == "x86_64")
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewBuild.snippetTargetIndex(in: targets + targets, source: source, platform: .iOS, architecture: "arm64")
        }
        #expect(throws: NativePipelineRequired.self) {
            try NativePreviewStaging.selectTarget(targets.filter { $0.architecture == "x86_64" }, source: source, platform: .iOS)
        }
    }

    @Test(arguments: [true, false])
    func dylibSourceUsesLinkedOrEmbeddedAppHost(embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FeaturePreview.swift")
        let dylib = root.appendingPathComponent("libFeature.dylib")
        try await compilePreviewLibrary(at: dylib)
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path]
                    + (!embedded && name == "Linked" ? [dylib.path] : []),
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: false)
        }
        let feature = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "libFeature.dylib",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", dylib.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        if embedded {
            let binary = root.appendingPathComponent("Linked.app/Frameworks/libFeature.dylib")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: dylib, to: binary)
        }
        let selected = try NativePreviewStaging.selectTarget(hosts + [feature], source: source, platform: .iOS)
        #expect(selected.host.outputURL == hosts[1].outputURL)
        #expect(selected.source.outputURL == feature.outputURL)
        #expect(selected.source.moduleName == feature.moduleName)
    }

    @Test(arguments: [true, false])
    func frameworkHostPrefersOnlyMatchingEmbeddedBinary(embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkView.swift")
        let frameworkBinary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try await compilePreviewLibrary(at: frameworkBinary)
        try await compilePreviewLibrary(at: root.appendingPathComponent("Unrelated.app/Frameworks/FixtureKit.framework/FixtureKit"), value: 1)
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: name == "Unrelated")
        }
        let framework = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", frameworkBinary.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        if embedded {
            let binary = root.appendingPathComponent("Linked.app/Frameworks/FixtureKit.framework/FixtureKit")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: frameworkBinary, to: binary)
        }
        let selected = try NativePreviewStaging.selectTarget(hosts + [framework], source: source, platform: .iOS)
        #expect(selected.host.outputURL == (embedded ? hosts[1].outputURL : framework.outputURL))
        #expect(selected.source.outputURL == framework.outputURL)
        #expect(selected.source.moduleName == framework.moduleName)
    }

    @Test(arguments: [true, false])
    func staticSourceUsesLinkedAppHost(linksObjects: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("PackageView.swift")
        let object = root.appendingPathComponent("PackageView.o")
        let archive = root.appendingPathComponent("FixturePackage.a")
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path]
                    + (!linksObjects && name == "Linked" ? [archive.path] : []),
                linkerWorkingDirectory: nil, objects: linksObjects && name == "Linked" ? [(object, Set<URL>())] : [],
                debugDylibEnabled: true, isRunnable: false)
        }
        let package = NativePreviewBuild.Target(moduleName: "FixturePackage", buildableName: "FixturePackage.a",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", archive.path],
            linkerWorkingDirectory: nil, objects: [(object, [source])], debugDylibEnabled: false, isRunnable: false)
        let selected = try NativePreviewStaging.selectTarget(hosts + [package], source: source, platform: .iOS)
        #expect(selected.host.outputURL == hosts[1].outputURL)
        #expect(selected.source.outputURL == package.outputURL)
        #expect(selected.source.moduleName == package.moduleName)
    }

    @Test(arguments: [false, true])
    func staticProductInLinkFileList(runnable: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("OwnApp.o\nFixturePackage.o\n".utf8).write(to: root.appendingPathComponent("Host.LinkFileList"))
        let source = root.appendingPathComponent("PackageView.swift")
        let product = root.appendingPathComponent("FixturePackage.o")
        let hosts = ["Unrelated", "Linked"].map { (name: String) in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["clang", "-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path,
                    name == "Linked" ? "-Xarch_arm64" : "-Xarch_x86_64", "-Wl,-filelist,Host.LinkFileList"],
                linkerWorkingDirectory: root.path, objects: [(root.appendingPathComponent("OwnApp.o"), [])],
                debugDylibEnabled: true, isRunnable: runnable && name == "Linked")
        }
        let package = NativePreviewBuild.Target(moduleName: "FixturePackage", buildableName: "FixturePackage.o",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", product.path],
            linkerWorkingDirectory: nil, objects: [(root.appendingPathComponent("PackageContent.o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        let selected = try NativePreviewStaging.selectTarget(hosts + [package], source: source, platform: .iOS)
        #expect(selected.host.outputURL == hosts[1].outputURL)
        #expect(selected.source.outputURL == package.outputURL)
        #expect(selected.source.moduleName == package.moduleName)

        var other = hosts[0]
        let list = root.appendingPathComponent("Removed.LinkFileList")
        let record = root.appendingPathComponent("Other.dat")
        other.linkCommandLine += ["-filelist", list.path, "-Xlinker", "-dependency_info", "-Xlinker", record.path]
        if !runnable { try Data("\0ld\0\u{10}Other.o\0".utf8).write(to: record) }
        let snippet = try NativePreviewStaging.selectTarget([other, hosts[1], package], source: source, platform: .iOS, forSnippet: true)
        #expect(snippet.host.outputURL == hosts[1].outputURL)
        if !runnable {
            try FileManager.default.removeItem(at: record)
            let manifest = root.appendingPathComponent("manifest.json")
            try JSONSerialization.data(withJSONObject: ["commands": [
                "Write": ["tool": "auxiliary-file", "outputs": [list.path]],
                "Ld": ["tool": "shell", "inputs": [list.path, root.appendingPathComponent("Other.o").path],
                       "outputs": [try #require(other.outputURL).path], "deps": [record.path]]
            ]]).write(to: manifest)
            other.buildManifest = manifest
            let recovered = try NativePreviewStaging.selectTarget([other, hosts[1], package], source: source, platform: .iOS, forSnippet: true)
            #expect(recovered.host.outputURL == hosts[1].outputURL)
            let missingList = #expect(throws: NativePipelineRequired.self) { try other.linkedInputs() }
            #expect(missingList?.reason?.contains(list.lastPathComponent) == true)
            other.linkCommandLine.append(product.path)
            let ambiguous = #expect(throws: NativePipelineRequired.self) {
                try NativePreviewStaging.selectTarget([other, hosts[1], package], source: source, platform: .iOS, forSnippet: true)
            }
            #expect(ambiguous?.reason?.contains(source.lastPathComponent) == true)
        }
    }

    @Test func aSuffixedArchiveCanProvideTheSelectedSource() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("libCore_debug.a")
        try Data().write(to: archive)
        try "@Included.cfg\n-Wl,-map,<CFGDIR>/Symbols/Original.map"
            .write(to: root.appendingPathComponent("Link.cfg"), atomically: true, encoding: .utf8)
        try "# Link the debug archive\n-Wl,-image_suffix,_debug\n$-Wl,-force_load,<CFGDIR>/libCore.a"
            .write(to: root.appendingPathComponent("Included.cfg"), atomically: true, encoding: .utf8)
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["clang", "--config=./Link.cfg",
                "-Wa,-defsym,VALUE=42",
                "-Xclang", "-fverify-debuginfo-preserve", "-Xclang", "-fverify-debuginfo-preserve-export=Verify.json",
                "-Xclang", "-split-dwarf-output", "-Xclang", "Original.dwo"],
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: true)
        #expect(try target.linksProduct(at: archive))
        let staged = try NativePreviewStaging.stagedLinkCommand(target, arguments: target.linkedInputs().driverArguments,
            output: root.appendingPathComponent("Staged"), directory: root) { $0 == archive.path ? "Replacement.a" : $0 }
        #expect(!staged.contains("Original.dwo"))
        #expect(!staged.contains { $0.contains("Verify.json") })
        #expect(!staged.contains { $0.contains("Link.cfg") || $0.contains("Symbols/Original.map") })
        #expect(staged.contains(root.appendingPathComponent("Original.map").path))
        #expect(staged.contains("-Wa,-defsym,VALUE=42"))
        #expect(try target.linkedInputs(in: staged).files.map(\.lastPathComponent) == ["Replacement.a"])
        try Data().write(to: root.appendingPathComponent("libCore_debug.dylib"))
        var library = target
        library.linkCommandLine = ["libtool", "-static", "-L", root.path, "-lCore_debug", "-o", "libMerged.a"]
        #expect(try library.linkedInputs().files == [archive])

        let framework = root.appendingPathComponent("system/Core.framework")
        let version = framework.appendingPathComponent("Versions/Current")
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
        let debug = version.appendingPathComponent("Core_debug")
        try Data().write(to: debug)
        let fallback = framework.appendingPathComponent("Core")
        try Data().write(to: fallback)
        library.linkCommandLine = ["clang", "-framework", "Core,_debug", "-Fsystem"]
        #expect(try library.linkedInputs().files == [fallback])
        library.linkCommandLine.append("-Wl,-search_in_sparse_frameworks")
        #expect(try library.linksProduct(at: debug))
        library.linkCommandLine = ["clang", "-Fsystem", "-Wl,-search_in_sparse_frameworks,-image_suffix,_debug", "-framework", "Core"]
        #expect(try library.linkedInputs().files == [fallback])
        try FileManager.default.removeItem(at: fallback)
        #expect(try library.linksProduct(at: debug))
    }

    @Test func forcedArchiveInputsFollowDarwinClangLinkOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let list = directory.appendingPathComponent("Objects.list")
        try Data("Registration.o\n".utf8).write(to: list)
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.o", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["clang", "-F", "Driver", "-Wl,-F,Forwarded", "-Xarch_arm64", "-map", "Main.o",
                "-iframeworkwithsysroot", "SDKFrameworks",
                "-Xlinker", "-force_load", "-Xlinker", "Forwarded.a",
                "-Wl,-L,Last", "-L", "First", "-Xarch_arm64", "-Wl,-L,Scoped",
                "-Wl,-platform_version,macos,15.4,27.3,-headerpad,0x2000,-compatibility_version,1.0,-current_version,1.1",
                "-Wl,-allowable_client,Client,-umbrella,Parent,-sub_umbrella,Child,-sub_library,libPart,-client_name,App",
                "-Wl,-duplicate_symbols,warning,-arch_variant_lto_cache_mismatch,suppress,-read_only_relocs,error",
                "-Wl,-poison_symbol,_unused,-multiply_defined,warning",
                "-Xarch_arm64", "Omitted.o", "-Xarch_arm64", "-Wl,-force_load,Scoped.a", "-force_load", "Direct.a",
                "-Wl,-filelist", "-u_register", "-u", "_second", "-Xlinker", list.path, "-Fsystem", "-o", "Host.o"],
            linkerWorkingDirectory: "/build", objects: [], debugDylibEnabled: false, isRunnable: false,
            inheritedLibraryPaths: ["Env", "Other"])
        let paths = try target.compilerSearchPaths(in: [
            "-Xcc", "-Xarch_x86_64", "-F", "Driver", "-Xcc", "-FIntel",
            "-Xfrontend", "-F", "-working-directory", "/work", "-Xfrontend", "/Vendor",
            "-Xcc", "-Xarch_arm64", "-Xcc", "-LDevice",
            "-Xfrontend", "-Xcc", "-Xfrontend", "-Xarch_x86_64",
            "-Xfrontend", "-Xcc", "-Xfrontend", "-LIntel",
            "-Xcc", "-Xarch_host", "-Xcc", "-iframeworkSystem",
            "-Lrelative", "-Xclang-linker", "-working-directory", "-Xclang-linker", "/other",
            "-Xlinker", "-L/Link", "-Xlinker", "-F/Link", "-Xclang-linker", "-L/Clang",
            "-Xclang-linker", "-F", "-Xclang-linker", "/Clang",
            "-Xclang-linker", "-Xlinker", "-Xclang-linker", "-F/Nested",
        ], relativeTo: directory)
        #expect(paths.filter { $0.argument == "-L" }.map(\.url.path)
            == ["/other/relative", "/work/relative", "/work/Device", "/Clang", "/Link"])
        #expect(paths.filter { $0.argument != "-L" }.map(\.url.path)
            == ["/Link", "/Nested", "/work/Driver", "/Vendor", "/work/System", "/Clang"])
        let outer = directory.appendingPathComponent("Outer.rsp")
        let nested = directory.appendingPathComponent("Inner File.rsp")
        try Data("@'Inner File.rsp'".utf8).write(to: outer)
        try Data("-LVendor".utf8).write(to: nested)
        var files: Set<URL> = []
        let forwarded = try target.compilerSearchPaths(in: [
            "-Xclang-linker", "-Xarch_x86_64", "-Xclang-linker", "-Wl,@Missing.rsp",
            "-Xclang-linker", "-Wl,-rpath,@loader_path/Frameworks,@Outer.rsp",
            "-Xclang-linker", "-working-directory", "-Xclang-linker", directory.path,
        ], relativeTo: directory.deletingLastPathComponent()) { file, exists in
            #expect(exists)
            files.insert(file)
        }
        #expect(files == [outer, nested])
        #expect(forwarded.map(\.url.path) == [directory.appendingPathComponent("Vendor").path])
        let inputs = try target.linkedInputs()
        #expect(inputs.files.map(\.lastPathComponent) == ["Direct.a", "Scoped.a", "Main.o", "Forwarded.a", "Registration.o"])
        #expect(inputs.searchPaths.map(\.url.lastPathComponent) == ["First", "Scoped", "Env", "Other", "Forwarded", "Last", "Driver", "system"])
        let output = directory.appendingPathComponent("Staged.o")
        var staged = target
        staged.linkCommandLine = try NativePreviewStaging.stagedLinkCommand(target, arguments: inputs.driverArguments,
            output: output, directory: directory) { $0 }
        #expect(staged.outputURL == output)
        #expect(try staged.linkedInputs().files == inputs.files)
        let missing = #expect(throws: NativePipelineRequired.self) {
            try target.linkedInputs(in: target.linkCommandLine + ["-Wl,@Removed.rsp"])
        }
        #expect(missing?.reason?.contains("Removed.rsp") == true)
    }

    @Test func clangOnlyTranslatesStandardLibraryRequestsInTheDriver() throws {
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "Main.o", "-lstdc++", "-Wl,-lstdc++"],
            linkerWorkingDirectory: "/build", objects: [], debugDylibEnabled: false, isRunnable: true)
        func libraries(_ flags: [String]) throws -> [String] {
            try target.linkedInputs(in: target.linkCommandLine + flags).items.compactMap {
                guard case .library(let library) = $0 else { return nil }
                return library.name
            }
        }
        #expect(try libraries([]) == ["c++", "stdc++"])
        #expect(try libraries(["-nostdlib++"]) == ["stdc++", "stdc++"])
        #expect(try libraries(["-stdlib=libstdc++"]) == ["stdc++", "stdc++"])
        #expect(try libraries(["-Wl,-possible-lswiftCore,-possible_framework,AppKit"]) == ["c++", "stdc++", "swiftCore", "AppKit"])
        #expect(try libraries(["-Wl,-lazy-lSupport,-lazy_framework,Marker,-lazy_library,Plugin.dylib"]) == ["c++", "stdc++", "Support", "Marker"])
    }

    @Test func clangCanLinkTheObjectiveCRuntimeThroughARC() throws {
        let target = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "Main.o"],
            linkerWorkingDirectory: "/build", objects: [], debugDylibEnabled: false, isRunnable: true)
        func linksRuntime(_ flags: [String]) throws -> Bool {
            try target.linkedInputs(in: target.linkCommandLine + flags).linksObjectiveCRuntime
        }
        #expect(try linksRuntime(["-fno-objc-arc", "-fobjc-arc"]))
        #expect(try !linksRuntime(["-fobjc-arc", "-fno-objc-arc"]))
        #expect(try linksRuntime(["-fobjc-link-runtime", "-fno-objc-arc"]))
        #expect(try !linksRuntime(["-fobjc-arc", "-nodefaultlibs"]))
        let direct = try target.linkedInputs(in: target.linkCommandLine + ["-ObjC++"])
        #expect(direct.arguments.map(\.value).contains("-ObjC"))
        let forwarded = try target.linkedInputs(in: target.linkCommandLine + ["-Wl,-ObjC++"])
        #expect(!forwarded.arguments.map(\.value).contains("-ObjC"))
    }

    @Test(arguments: ["/usr/bin/false", "/usr/bin/true"])
    func unavailableSwiftLinkOptionsRequireTheNativePipeline(helper: String) async throws {
        let installation = try await previewInstallation()
        await #expect(throws: NativePipelineRequired.self) {
            _ = try await SwiftLinkOptions.load(using: URL(filePath: helper), installation: installation)
        }
    }

    @Test func swiftForwardsDirectLinkerInputsBeforeClangArguments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clang = root.appendingPathComponent("Link Inputs")
        try FileManager.default.createDirectory(at: clang, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Tail.o\n".utf8).write(to: clang.appendingPathComponent("Tail.LinkFileList"))
        var host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["swiftc", "-target", NativePreviewPlatform.macOS.triple, "-module-name", "Host", "Sample.a", "Main.o",
                "-Xlinker", "-x", "-Xlinker", "-map", "-Xlinker", "/build/Host.map",
                "-Fsystem", "SDK", "-Xclang-linker", "-working-directory", "-Xclang-linker", "Link Inputs",
                "-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl,-force_load",
                "-Xclang-linker", "Source.a", "-Xclang-linker", "-Xlinker",
                "-Xcc", "-DFIXTURE", "-Xclang-linker", "Nested.a", "-Xlinker", "Direct.a", "-Xlinker", "-force_load", "-o", "Host",
                "-Xclang-linker", "-Fsystem",
                "--", "-Fsystem", "-D", "DEBUG", "-Xlinker", "-filelist", "-Xlinker", "Tail.LinkFileList"],
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: true)
        try await host.resolveLinkCommand(swiftOptions: { try await SwiftLinkOptions.read(from: previewInstallation()) }) { nil }
        let inputs = try host.linkedInputs()
        #expect(inputs.files.map(\.lastPathComponent) == ["Sample.a", "Main.o", "Tail.o", "Direct.a", "Source.a", "Nested.a"])
        #expect(inputs.files.allSatisfy { $0.deletingLastPathComponent().path == clang.path })
        let command = try NativePreviewStaging.stagedLinkCommand(host, arguments: inputs.driverArguments,
            output: root.appendingPathComponent("Staged"), directory: root) { $0 == "Source.a" ? nil : $0 }
        let staged = try host.linkedInputs(in: command)
        #expect(staged.files.map(\.lastPathComponent) == ["Sample.a", "Main.o", "Tail.o", "Direct.a", "Nested.a"])
        #expect(staged.searchPaths.map(\.url.lastPathComponent) == ["system", "SDK", "system"])
        #expect(command.contains(root.appendingPathComponent("Host.map").path))
        #expect(!command.contains("-force_load"))
    }

    private func linkProcess(installation: NativeXcodeInstallation, artifacts: URL) -> NativePreviewProcess {
        // /usr/bin/swift can add LIBRARY_PATH. Clang inserts it between
        // -Xarch linker flags and their positional operands in these fixtures.
        var environment = ProcessInfo.processInfo.environment
        environment["LIBRARY_PATH"] = nil
        return NativePreviewProcess(installation: installation, artifacts: artifacts, baseEnvironment: environment)
    }

    @Test(arguments: ["-filelist", "-map", "-Xlinker", "-Wl", "-Xarch"])
    func swiftLinkPreservesPositionalInputsAndDriverOptions(option: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let stage = root.appendingPathComponent("Stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let source = root.appendingPathComponent("Main.c")
        let main = root.appendingPathComponent("Main.o")
        let libraryDirectory = option == "-Xlinker" ? root.appendingPathComponent("Override") : root
        let library = libraryDirectory.appendingPathComponent(option == "-Wl" ? "libocation_debug.dylib" : "libocation.dylib")
        if option == "-Xlinker" {
            let shadowed = root.appendingPathComponent("libocation.dylib")
            try await compilePreviewLibrary(at: shadowed, value: 13, platform: .macOS, installName: shadowed.path)
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", shadowed.path])
        }
        try await compilePreviewLibrary(at: library, value: 42, platform: .macOS, installName: library.path)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", library.path])
        try Data(#"int puts(const char *); int preview_fixture_value(void); int main(void) { puts("linked"); return preview_fixture_value() != 42; }"#.utf8)
            .write(to: source)
        let optimizations = option == "-Xlinker" ? ["-flto"] : option == "-Wl" ? ["-flto=thin"] : []
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang"] + optimizations + ["-c", source.path, "-o", main.path])
        let list = option != "-map"
        let operand = root.appendingPathComponent(list ? "Host's List.LinkFileList" : "Host \\ original.map")
        let original = Data((list ? main.path + "\n" : "existing map").utf8)
        try original.write(to: operand)
        let inputs = list ? ["-library-level", "api", "-language-mode", "6"]
            : ["-I", root.path, operand.path, "-Xlinker", main.path]
        let runtime = list ? ["-no-link-objc-runtime", "-link-objc-runtime"] : ["-link-objc-runtime", "-no-link-objc-runtime"]
        let product = root.appendingPathComponent("Host")
        try original.write(to: product)
        let report = root.appendingPathComponent("Host.opt.yaml")
        let cache = root.appendingPathComponent("Build Cache", isDirectory: true)
        var commandLine = ["swiftc", "-sdk", sdk, "-target", NativePreviewPlatform.macOS.triple] + runtime + inputs
        commandLine += ["-L", root.path, "-location", "-o", product.path]
        switch option {
        case "-Xlinker":
            try original.write(to: report)
            commandLine += ["-Xlinker", "-mllvm", "-Xlinker", "-lto-pass-remarks-output",
                            "-Xclang-linker", "-Wl,-mllvm," + report.path]
            commandLine += ["--", "-L" + libraryDirectory.path, "-Xlinker", "-filelist", "-Xlinker", operand.path]
        case "-Wl":
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
            commandLine += ["-Xclang-linker", "-Wl,-cache_path_lto," + cache.path + ",-prune_interval_lto,0,-prune_after_lto,3600,-max_relative_cache_size_lto,25"]
            commandLine += ["-driver-filelist-threshold", "1", "--", "-Wl,-image_suffix,_debug,-filelist," + operand.path]
        case "-Xarch":
            commandLine += ["--", "-Xarch_arm64", "-Wl,-filelist," + operand.path]
        default:
            commandLine += ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + option]
            if list { commandLine += ["--", operand.path] }
        }
        var host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: commandLine,
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: true)
        let installation = try await previewInstallation()
        let process = linkProcess(installation: installation, artifacts: root)
        try await host.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        let linked = try host.linkedInputs()
        #expect(linked.files == (list ? [main, library] : [library, main]))
        #expect(linked.linksObjectiveCRuntime == list)
        let output = stage.appendingPathComponent("Host")
        let command = try NativePreviewStaging.stagedLinkCommand(host, arguments: linked.driverArguments,
            output: output, directory: stage, linkerArguments: ["-why_load"]) { $0 }
        let plan = try await process.xcrun(["--sdk", "macosx", command[0], "-driver-print-jobs"] + command.dropFirst())
        #expect(plan.contains("-fobjc-link-runtime") == list)
        #expect(plan.contains("-Xlinker -why_load"))
        _ = try await process.xcrun(["--sdk", "macosx"] + command)
        if option == "-Xlinker" { #expect(try Data(contentsOf: report) == original) }
        if option == "-Wl" { #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).isEmpty) }
        #expect(try Data(contentsOf: product) == original)
        #expect(try await previewBinaryOutput(output.path, []) == "linked\n")
        #expect(try Data(contentsOf: operand) == original)
    }

    @Test(arguments: ["archive", "autolink", "forwarded", "object", "filelist", "working", "joined", "scoped", "tilde", "stdin",
                      "ordered", "orderedLinker", "orderedClang", "orderedScoped", "scopedForceLoad", "scopedList", "orderedForceLoad", "module"])
    func swiftPreviewHostReplacesItsStaticInputs(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Staged/Preview.app")
        let products = app.appendingPathComponent("Contents/Frameworks")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = try await previewInstallation()
        let process = NativePreviewProcess(installation: installation, artifacts: root)
        let compiler = try await process.xcrun(["--find", "swiftc"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let sdk = try await process.xcrun(["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let code = root.appendingPathComponent("Source.c")
        let object = switch kind {
        case "working", "joined": root.appendingPathComponent("Input/-Xarch_arm64.o")
        case "tilde": root.appendingPathComponent("~/Input/~/Source.o")
        default: root.appendingPathComponent("Source.o")
        }
        try FileManager.default.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = root.appendingPathComponent("libSource.a")
        try Data("int preview_value(void) { return 42; }".utf8).write(to: code)
        let compile = ["clang", "-c", code.path, "-o", object.path]
        _ = try await process.xcrun(["--sdk", "macosx"] + compile)
        let archiveCommand = ["libtool", "-static", object.path, "-o", archive.path]
        let input = ["archive", "autolink", "forwarded"].contains(kind) ? archive : object
        if input == archive { _ = try await process.xcrun(archiveCommand) }
        var sourceCommand = input == archive ? archiveCommand : compile
        let inputs: [String]
        let module = root.appendingPathComponent("Original.swiftmodule")
        let scanDiagnostics = root.appendingPathComponent("Scan.dia")
        switch kind {
        case "autolink":
            let client = root.appendingPathComponent("Client.o")
            _ = try await process.xcrun(["--sdk", "macosx", "clang", "-Xclang", "--linker-option=-lSource",
                "-c", "-x", "c", "/dev/null", "-o", client.path])
            inputs = [client.path, "-L", root.path, "-Xlinker", "-all_load",
                "-Xlinker", "-dependency_info", "-Xlinker", root.appendingPathComponent("Host.dat").path]
        case "module":
            let extra = root.appendingPathComponent("Linked.swift")
            try "public func linked() -> Int { 13 }".write(to: extra, atomically: true, encoding: .utf8)
            try Data("original".utf8).write(to: module)
            try Data("scan".utf8).write(to: scanDiagnostics)
            inputs = ["-parse-as-library", "-emit-module-path", module.path, "-ir-output-dir", root.path, "-sil-output-dir", root.path,
                      "-explicit-module-build", "-dependency-scan-serialize-diagnostics-path", scanDiagnostics.path, extra.path, input.path]
        case "forwarded": inputs = ["--", "-Wl,-force_load," + input.path]
        case "working": inputs = ["-working-directory", object.deletingLastPathComponent().path, "--", object.lastPathComponent]
        case "joined": inputs = ["-working-directory=Input", "-F", "Frameworks", "-FJoined", "--", object.lastPathComponent]
        case "tilde": inputs = ["-working-directory", "~/Input", "--", "~/Source.o"]
        case "stdin": inputs = ["-working-directory", root.path, "--", "-", object.path]
        case "ordered", "orderedLinker", "orderedClang", "orderedScoped":
            let main = root.appendingPathComponent("Main.o")
            let other = root.appendingPathComponent("Other.o")
            _ = try await process.xcrun(["--sdk", "macosx", "clang", "-c", "-x", "c", "/dev/null", "-o", main.path])
            try FileManager.default.copyItem(at: main, to: other)
            inputs = switch kind {
            case "orderedLinker": ["-Xlinker", object.path, "-Xlinker", other.path, "--", main.path]
            case "orderedClang": [main.path, "-Xclang-linker", "-Wl," + object.path + "," + other.path]
            case "orderedScoped": [main.path, "-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + object.path + "," + other.path]
            default: ["-Xlinker", other.path, "--", main.path, object.path]
            }
        case "scoped", "scopedForceLoad", "scopedList", "orderedForceLoad":
            let extra = root.appendingPathComponent("Extra.o")
            let combined = root.appendingPathComponent("Combined.o")
            _ = try await process.xcrun(["--sdk", "macosx", "clang", "-c", "-x", "c", "/dev/null", "-o", extra.path])
            sourceCommand = ["clang", "-r", "-nostdlib", extra.path, object.path, "-o", combined.path]
            _ = try await process.xcrun(["--sdk", "macosx"] + sourceCommand)
            let scoped = ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + extra.path]
            if kind == "orderedForceLoad" {
                let other = root.appendingPathComponent("Other.o")
                let main = root.appendingPathComponent("Main.o")
                try FileManager.default.copyItem(at: extra, to: other)
                try FileManager.default.copyItem(at: extra, to: main)
                inputs = ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + other.path + "," + extra.path,
                          "--", "-force_load", object.path, main.path]
            } else if kind == "scopedList" {
                let list = root.appendingPathComponent("Host.LinkFileList")
                try Data((extra.path + "\n").utf8).write(to: list)
                inputs = ["-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl,-filelist," + list.path, object.path]
            } else if kind == "scopedForceLoad" {
                inputs = scoped + ["--", "-Wl,-force_load," + object.path]
            } else {
                inputs = scoped + [object.path]
            }
        case "filelist":
            let list = root.appendingPathComponent("Host.LinkFileList")
            try Data((object.path + "\n").utf8).write(to: list)
            inputs = ["-driver-filelist-threshold", "1", "--", "-Wl,-filelist," + list.path]
        default: inputs = ["-working-directory", root.path, input.path]
        }
        let source = NativePreviewBuild.Target(moduleName: "Source", buildableName: input.lastPathComponent, sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: sourceCommand, linkerWorkingDirectory: root.path,
            objects: [(object, [code])], debugDylibEnabled: false, isRunnable: false)
        var host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64",
            linkCommandLine: [compiler, "-sdk", sdk, "-emit-library", "-o",
                              kind == "joined" ? "Host.dylib" : root.appendingPathComponent("Host.dylib").path] + inputs,
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: true, isRunnable: true)
        if kind == "autolink" { _ = try await process.run(compiler, Array(host.linkCommandLine.dropFirst())) }
        try await host.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        #expect(try host.linksProduct(at: input))
        if kind == "joined" {
            #expect(host.outputURL == root.appendingPathComponent("Input/Host.dylib"))
            let paths = try host.linkedInputs().searchPaths
            #expect(paths.map(\.url.path) == ["Frameworks", "Joined"].map { root.appendingPathComponent("Input/" + $0).path })
        }
        let linked = try await NativePreviewStaging.linkStaticProduct(source, host: host, in: app, products: products, platform: .macOS,
            process: process)
        if kind == "module" {
            #expect(try Data(contentsOf: module) == Data("original".utf8))
            #expect(try Data(contentsOf: scanDiagnostics) == Data("scan".utf8))
            for name in ["Linked.ll", "Linked.sil"] {
                #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
            }
            let symbols = try await process.xcrun(["nm", "-gUj", linked.url.path])
            let names = try await process.xcrun(["swift-demangle"] + symbols.split(separator: "\n").map(String.init))
            #expect(names.contains("Host.linked()"))
        }
        if kind == "orderedForceLoad" {
            #expect(linked.linkInputs.map(\.lastPathComponent) == ["Combined.o", "Other.o", "Main.o"])
        } else if kind == "orderedScoped" {
            #expect(linked.linkInputs.map(\.lastPathComponent) == ["Source.o", "Other.o", "Main.o"])
        } else if kind.hasPrefix("ordered") {
            #expect(linked.linkInputs.map(\.lastPathComponent) == ["Main.o", "Source.o", "Other.o"])
        }
        let symbols = try await process.xcrun(["nm", "-gUj", linked.url.path])
        #expect(symbols.contains("_preview_value"))
    }

    @Test(arguments: [false, true])
    func stagedAppCleanupPreservesArtifacts(fails: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = root.appendingPathComponent("preview.png")
        let log = root.appendingPathComponent("process.log")
        try Data("snapshot".utf8).write(to: snapshot)
        try Data("diagnostic".utf8).write(to: log)
        var stagedApp: URL?
        do {
            let value = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                let app = directory.appendingPathComponent("PreviewAgent.app")
                stagedApp = app
                try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
                try Data("application".utf8).write(to: app.appendingPathComponent("Executable"))
                let products = app.deletingLastPathComponent().appendingPathComponent("Products/Debug")
                try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
                try Data("source image".utf8).write(to: products.appendingPathComponent("Source.dylib"))
                if fails { throw NativePipelineRequired() }
                return "rendered"
            }
            #expect(!fails)
            #expect(value == "rendered")
        } catch {
            #expect(fails)
            #expect(error is NativePipelineRequired)
        }
        let app = try #require(stagedApp)
        #expect(!FileManager.default.fileExists(atPath: app.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: snapshot) == Data("snapshot".utf8))
        #expect(try Data(contentsOf: log) == Data("diagnostic".utf8))
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .macOS], [false, true])
    func frameworkUsesAnEmbeddedAppOrItsOwnProduct(platform: NativePreviewPlatform, embedded: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkView.swift")
        let binary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try await compilePreviewLibrary(at: binary, platform: platform)
        let framework = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: platform.rawValue, sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", binary.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        var targets = [framework]
        if embedded {
            let app = root.appendingPathComponent("Host.app")
            let copy = platform.frameworksDirectory(in: app).appendingPathComponent("FixtureKit.framework/FixtureKit")
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: binary, to: copy)
            targets.append(NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: platform.rawValue,
                sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", platform.executableDirectory(in: app).appendingPathComponent("Host.debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: true))
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: platform)
        #expect(selected.source.moduleName == "FixtureKit")
        #expect(selected.host.moduleName == (embedded ? "Host" : "FixtureKit"))
    }

    @Test func linkedDynamicFrameworkWithoutEmbeddingUsesItsOwnProduct() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkView.swift")
        let binary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try await compilePreviewLibrary(at: binary, platform: .macOS)
        let framework = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", binary.path],
            linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)
        let appImage = root.appendingPathComponent("Host.app/Contents/MacOS/Host.debug.dylib")
        let app = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: [binary.path, "-o", appImage.path],
            linkerWorkingDirectory: nil, objects: [], debugDylibEnabled: true, isRunnable: true)
        let selected = try NativePreviewStaging.selectTarget([framework, app], source: source, platform: .macOS)
        #expect(selected.source.moduleName == "FixtureKit")
        #expect(selected.host.moduleName == "FixtureKit")
    }

    @Test(arguments: [false, true])
    func staticFrameworkUsesItsOwnProductOrItsLinkedApp(forceLoad: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = NativePreviewSession(directory: root, artifactsRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("FrameworkPreview.swift")
        let coreSource = root.appendingPathComponent("FrameworkCore.swift")
        let binary = root.appendingPathComponent("FixtureKit.framework/FixtureKit")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let object = root.appendingPathComponent("FrameworkPreview.o")
        let core = root.appendingPathComponent("FrameworkCore.o")
        let previewCode = root.appendingPathComponent("FrameworkPreviewValue.c")
        let previewObject = root.appendingPathComponent("FrameworkPreviewValue.o")
        let packageCode = root.appendingPathComponent("Package.c")
        let packageObject = root.appendingPathComponent("Package.o")
        let mergedCode = root.appendingPathComponent("Merged.c")
        let mergedObject = root.appendingPathComponent("Merged.o")
        let mergedArchive = root.appendingPathComponent("Merged.a")
        let registration = root.appendingPathComponent("Registration.c")
        let registrationObject = root.appendingPathComponent("Registration.o")
        let support = root.appendingPathComponent("Vendor/libSupport.dylib")
        let supportCode = root.appendingPathComponent("Support.c")
        try FileManager.default.createDirectory(at: support.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("int support_value(void) { return 10; }".utf8).write(to: supportCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", supportCode.path,
            "-Wl,-install_name,@rpath/libSupport.dylib", "-o", support.path])
        try Data("int package_value(void) { return 8; }".utf8).write(to: packageCode)
        try Data("int merged_value(void) { return 4; }".utf8).write(to: mergedCode)
        try Data("""
        #include <stdlib.h>
        __attribute__((constructor)) static void registerMember(void) { setenv("SNIPPET_MERGED_MEMBER", "loaded", 1); }
        """.utf8).write(to: registration)
        for (code, output) in [(packageCode, packageObject), (mergedCode, mergedObject), (registration, registrationObject)] {
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", output.path])
        }
        try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", mergedObject.path, registrationObject.path, "-o", mergedArchive.path])
        try Data("""
        extern int support_value(void), package_value(void), merged_value(void);
        extern const char *zlibVersion(void);
        int static_preview_value(void) { return support_value() + package_value() + merged_value() + (zlibVersion() != 0 ? 0 : 1); }
        """.utf8).write(to: previewCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-flto", "-c", previewCode.path, "-o", previewObject.path])
        try Data("""
        import Foundation
        @objc(HostedStaticResourceToken) public final class HostedStaticResourceToken: NSObject {}
        @_silgen_name("static_preview_value") func previewValue() -> Int32
        @_cdecl("static_core_value") public func coreValue() -> Int32 { 7 }
        """.utf8).write(to: coreSource)
        try Data("""
        import SwiftUI
        #Preview { Text("Unreferenced preview member") }
        """.utf8).write(to: source)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-module-name", "FixtureKit", "-target",
            NativePreviewPlatform.macOS.triple, "-Fsystem", URL(filePath: sdk).appendingPathComponent("System/Library/Frameworks").path,
            source.path, "-o", object.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compileCommand)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "swiftc", "-parse-as-library", "-c",
            "-module-name", "FixtureKit", "-target", NativePreviewPlatform.macOS.triple, coreSource.path, "-o", core.path])
        let marker = root.appendingPathComponent("Marker.framework/Marker")
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", packageObject.path, "-o", marker.path])
        let archiveCommand = ["libtool", "-static", core.path, object.path, previewObject.path, mergedArchive.path,
            "-ref-framework", "Marker", "-ref-lz", "-o", binary.path]
        try await previewBinaryOutput("/usr/bin/xcrun", archiveCommand)
        let target = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: archiveCommand,
            linkerWorkingDirectory: nil, objects: [(core, [coreSource]), (object, [source]), (previewObject, [previewCode])],
            debugDylibEnabled: false,
            isRunnable: false, compilerCommand: .init(arguments: compileCommand, workingDirectory: root))
        let standalone = try NativePreviewStaging.selectTarget([target], source: source, platform: .macOS)
        #expect(standalone.host.moduleName == "FixtureKit")
        let appURL = root.appendingPathComponent("Host.app")
        let appImage = appURL.appendingPathComponent("Contents/MacOS/Host.debug.dylib")
        let resources = appURL.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: appImage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.StaticHost",
            "CFBundleExecutable": "Host", "CFBundleName": "Host", "CFBundlePackageType": "APPL"], format: .binary, options: 0)
            .write(to: appURL.appendingPathComponent("Contents/Info.plist"))
        try Data("host resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        let appCode = root.appendingPathComponent("Host.m")
        let appObject = root.appendingPathComponent("Host.o")
        let autolink = forceLoad ? #"__asm__(".linker_option \"-framework\", \"FixtureKit\"");"# : ""
        try Data("""
        #import <Foundation/Foundation.h>
        \(autolink)
        extern int static_core_value(void), support_value(void), package_value(void), merged_value(void);
        int app_host_value(void) { return static_core_value() + support_value() + package_value(); }
        int main(void) { return 99; }
        """.utf8).write(to: appCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", appCode.path, "-o", appObject.path])
        let categoryCode = root.appendingPathComponent("Category.m")
        let categoryObject = root.appendingPathComponent("Category.o")
        let categoryArchive = root.appendingPathComponent("Category.a")
        try Data("""
        #import <Foundation/Foundation.h>
        @interface NSObject (PreviewCategory)
        -(int)previewCategoryValue;
        @end
        @implementation NSObject (PreviewCategory)
        -(int)previewCategoryValue { return 12; }
        @end
        """.utf8).write(to: categoryCode)
        let runtimeCode = root.appendingPathComponent("RuntimeOnly.m")
        let runtimeObject = root.appendingPathComponent("RuntimeOnly.o")
        let runtimeArchive = root.appendingPathComponent("libRuntimeOnly.a")
        try Data("""
        #import <Foundation/Foundation.h>
        @interface PreviewRuntimeOnly : NSObject
        -(int)runtimeValue;
        @end
        @implementation PreviewRuntimeOnly
        -(int)runtimeValue { return 13; }
        @end
        """.utf8).write(to: runtimeCode)
        for (code, output, archive) in [(categoryCode, categoryObject, categoryArchive), (runtimeCode, runtimeObject, runtimeArchive)] {
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", output.path])
            try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", output.path, "-o", archive.path])
        }
        let fileList = root.appendingPathComponent("Host.LinkFileList")
        let listedObjects = [appObject.lastPathComponent, packageObject.lastPathComponent] + (forceLoad ? [] : [core.lastPathComponent])
        try Data((listedObjects.joined(separator: "\n") + "\n").utf8).write(to: fileList)
        let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "clang"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let swiftLibraries = URL(filePath: compiler).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/swift/macosx")
        let dependencyInfo = root.appendingPathComponent("Host_dependency_info.dat")
        let ltoOutput = root.appendingPathComponent("Host_lto.o")
        let linkMap = root.appendingPathComponent("Host.map")
        let layout = root.appendingPathComponent("Host Layout.txt")
        let graph = root.appendingPathComponent("Host.dot")
        let debugSymbols = root.appendingPathComponent("Debug Symbols")
        try FileManager.default.createDirectory(at: debugSymbols, withIntermediateDirectories: true)
        let linkSource = root.appendingPathComponent("Extra.c")
        try Data("int extra_value(void) { return 19; }".utf8).write(to: linkSource)
        try FileManager.default.copyItem(at: mergedArchive, to: root.appendingPathComponent("libSupport.a"))
        var appCommand = [compiler, "-D", "DEBUG", "-U", "RELEASE", "-Xlinker", linkMap.path,
            "-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk, "-dynamiclib", "-fobjc-link-runtime",
            "-filelist", forceLoad ? fileList.path + "," + root.path : fileList.path,
            "-F", root.path, "-L", root.path, "-L", support.deletingLastPathComponent().path, "-Xarch_arm64", "-Wl,-search_dylibs_first,-map",
            "-lSupport", "-lz", "-L" + swiftLibraries.path, "-L/usr/lib/swift", "-framework", "Foundation",
            "-Xlinker", "-load_hidden", "-Xlinker", categoryArchive.path,
            "-lRuntimeOnly", "-Wl,-force-lRuntimeOnly", "-Xlinker", "-alias", "-Xlinker", "_main",
            "-Xlinker", "___debug_main_executable_dylib_entry_point", "-install_name", "@rpath/Host.debug.dylib",
            "-Xlinker", "-dependency_info", "-Xlinker", dependencyInfo.path, "-Xlinker", "-object_path_lto", "-Xlinker", ltoOutput.path,
            "-Xlinker", "-trace_symbol_layout_file", "-Xlinker", layout.path,
            "-Xlinker", "-dot", "-Xlinker", graph.path,
            "-Xlinker", "-headerpad", "-Xlinker", "0x2000",
            "-Xlinker", "-no_adhoc_codesign", "-o", appImage.path]
        if forceLoad {
            let response = root.appendingPathComponent("Host arguments.rsp")
            let vendor = support.deletingLastPathComponent()
            let other = vendor.appendingPathComponent("FixtureKit.framework/FixtureKit")
            try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
            let code = vendor.appendingPathComponent("Other.c")
            let member = vendor.appendingPathComponent("Other.o")
            try Data("int other_value(void) { return 42; }".utf8).write(to: code)
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", member.path])
            try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", member.path, "-o", other.path])
            // The named framework and the force-loaded path refer to different archives.
            appCommand.insert(contentsOf: ["-F", vendor.path], at: 1)
            appCommand += ["-framework", "FixtureKit", "-u", "_other_value"]
            // Expanding these paths alongside the other flags exceeds Process's argument limit.
            try String(repeating: "\"-L\(root.path)\"\n", count: 4_096)
                .write(to: response, atomically: true, encoding: .utf8)
            appCommand += [mergedArchive.path, "-ObjC", "@" + response.path]
        } else { appCommand += ["-framework", "FixtureKit"] }
        appCommand += ["-Xlinker", "-force_load", "-Xlinker", forceLoad ? binary.path : mergedArchive.path, "-g", linkSource.path]
        appCommand += forceLoad ? ["-dsym-dir", debugSymbols.path] : ["-dsym-dir" + debugSymbols.path]
        let installation = try await previewInstallation()
        let process = linkProcess(installation: installation, artifacts: root)
        _ = try await process.run(compiler, Array(appCommand.dropFirst()), directory: root)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", appImage.path])
        let appSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", appImage.path])
        #expect(appSymbols.contains("_static_preview_value") == forceLoad)
        #expect(!NativePreviewStaging.registryNames(in: appSymbols).isEmpty == forceLoad)
        try Data(contentsOf: packageObject).write(to: ltoOutput)
        let launcher = appImage.deletingLastPathComponent().appendingPathComponent("Host")
        let preview = appImage.deletingLastPathComponent().appendingPathComponent("__preview.dylib")
        let stub = root.appendingPathComponent("Launcher.c")
        try Data("int main(void) { return 0; }".utf8).write(to: stub)
        let universal = ["--sdk", "macosx", "clang", "-arch", "arm64", "-arch", "x86_64"]
        try await previewBinaryOutput("/usr/bin/xcrun", universal + [stub.path, "-o", launcher.path])
        try await previewBinaryOutput("/usr/bin/xcrun", universal + ["-dynamiclib", supportCode.path, "-o", preview.path])
        // Cover a fully signed app and a build where only the linker signs arm64.
        if forceLoad {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", preview.path])
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", appURL.path])
        }
        let protectedFiles = [binary, support, appImage, launcher, preview, fileList, dependencyInfo, mergedArchive,
                              ltoOutput, linkMap, layout, graph, marker]
        let originals = try protectedFiles.map { try Data(contentsOf: $0) }
        let app = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: appCommand,
            linkerWorkingDirectory: root.path, objects: [(appObject, []), (packageObject, [])], debugDylibEnabled: true, isRunnable: true)
        let hosted = try NativePreviewStaging.selectTarget([target, app], source: source, platform: .macOS)
        #expect(hosted.host.moduleName == "Host")
        #expect(hosted.source.moduleName == "FixtureKit")
        // A post-build phase can remove intermediates while the archive remains usable.
        if forceLoad {
            try FileManager.default.removeItem(at: previewObject)
            try FileManager.default.removeItem(at: core)
        }
        let frontend = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "swift-frontend"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var snippetTarget = hosted.source
        // Both consumers build this target, but only the app links it.
        snippetTarget.dependencies = [.init(moduleName: "RuntimeOnly", buildableName: "libRuntimeOnly.a", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: ["libtool", "-static", runtimeObject.path, "-o", runtimeArchive.path],
            linkerWorkingDirectory: root.path, objects: [(runtimeObject, [runtimeCode])], debugDylibEnabled: false, isRunnable: false)]
        snippetTarget.compilerCommand.arguments = [frontend, "-frontend", "-c", "-module-name", "FixtureKit", "-target",
            NativePreviewPlatform.macOS.triple, "-parse-as-library", "-sdk", sdk, "-primary-file", coreSource.path, "-o", core.path]
        let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: coreSource.lastPathComponent,
            codeSnippet: """
            print(previewValue(), Bundle(for: HostedStaticResourceToken.self).bundleIdentifier ?? "missing")
            print(ProcessInfo.processInfo.environment["SNIPPET_MERGED_MEMBER"] ?? "missing")
            print(NSClassFromString("PreviewRuntimeOnly") != nil)
            """,
            purpose: "Read a value that uses libraries provided by the host", timeout: nil)
        let snippetOutput = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
            let program = try await snippet.build(source: coreSource, selection: .init(source: snippetTarget, host: hosted.host),
                platform: .macOS, directory: directory, session: session, process: process)
            let symbols = try NativePreviewBinary.previewSymbols(in: [program.executable])
            #expect(!symbols.registryNames.isEmpty == forceLoad)
            return try await process.run(program.executable.path, [], environment: program.environment, directory: directory)
        }
        #expect(snippetOutput == "22 dev.lynnswap.StaticHost\nloaded\ntrue\n")
        let tool = root.appendingPathComponent("Consumer")
        let toolCommand = ["swiftc", "-target", NativePreviewPlatform.macOS.triple, appObject.path, "-F", root.path,
            "-Xlinker", "-all_load", support.path, "-o", tool.path]
            + (forceLoad ? ["-Xlinker", "-dependency_info", "-Xlinker", root.appendingPathComponent("Consumer.dat").path]
                : [core.path, previewObject.path, packageObject.path, mergedArchive.path, "-lz"])
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + toolCommand)
        if !forceLoad {
            try FileManager.default.removeItem(at: core)
            try FileManager.default.removeItem(at: previewObject)
        }
        var consumer = NativePreviewBuild.Target(moduleName: "Consumer", buildableName: "Consumer", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: toolCommand, linkerWorkingDirectory: root.path,
            objects: [(appObject, []), (packageObject, [])], debugDylibEnabled: false, isRunnable: true)
        try await consumer.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        let commandLine = try NativePreviewStaging.selectTarget([snippetTarget, consumer], source: coreSource, platform: .macOS,
            forSnippet: true)
        #expect(commandLine.host.outputURL == tool)
        let result = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
            let program = try await snippet.build(source: coreSource, selection: commandLine,
                platform: .macOS, directory: directory, session: session, process: process)
            let symbols = try NativePreviewBinary.previewSymbols(in: [program.executable])
            #expect(!symbols.registryNames.isEmpty == forceLoad)
            return try await process.run(program.executable.path, [], directory: directory)
        }
        #expect(result.hasPrefix("22 "))
        #expect(result.hasSuffix("\nloaded\nfalse\n"))
        if !forceLoad {
            let wrapper = root.appendingPathComponent("libCombined.a")
            let command = ["libtool", "-static", binary.path, "-o", wrapper.path]
            try await previewBinaryOutput("/usr/bin/xcrun", command)
            let combined = NativePreviewBuild.Target(moduleName: "Combined", buildableName: wrapper.lastPathComponent,
                sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: command, linkerWorkingDirectory: root.path,
                objects: [], debugDylibEnabled: false, isRunnable: false)
            let sibling = NativePreviewBuild.Target(moduleName: "Marker", buildableName: "Marker.framework", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: ["libtool", "-static", "-filelist", "Removed.LinkFileList", "-o", marker.path],
                linkerWorkingDirectory: root.path, objects: [(packageObject, [])], debugDylibEnabled: false, isRunnable: false)
            consumer.linkCommandLine = ["swiftc", "-target", NativePreviewPlatform.macOS.triple, appObject.path,
                "-F", root.path, "-framework", "Marker", "-Xlinker", "-all_load", support.path, "-L", root.path, "-lCombined", "-o", tool.path]
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + consumer.linkCommandLine)
            try await consumer.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            let nested = try NativePreviewStaging.selectTarget([consumer, sibling, combined, snippetTarget], source: coreSource,
                platform: .macOS, forSnippet: true)
            try #require(nested.host.outputURL == tool)
            let wrapped = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                let program = try await snippet.build(source: coreSource, selection: nested,
                    platform: .macOS, directory: directory, session: session, process: process)
                return try await process.run(program.executable.path, [], directory: directory)
            }
            #expect(wrapped == result)

            // The snippet is the first caller of the selected archive member.
            let partial = root.appendingPathComponent("Combined.o")
            let partialCommand = ["clang", "-target", NativePreviewPlatform.macOS.triple, "-r", "-nostdlib",
                categoryObject.path, wrapper.path, "-o", partial.path]
            try await previewBinaryOutput("/usr/bin/xcrun", partialCommand)
            var relocatable = combined
            relocatable.linkCommandLine = partialCommand
            consumer.linkCommandLine = ["swiftc", "-emit-library", "-target", NativePreviewPlatform.macOS.triple,
                partial.path, "-Xlinker", "-all_load", "-F", root.path, "-framework", "Marker", "-framework", "Foundation",
                support.path, "-lz", "-o", tool.path]
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + consumer.linkCommandLine)
            let lazy = try NativePreviewStaging.selectTarget([consumer, relocatable, combined, snippetTarget], source: coreSource,
                platform: .macOS, forSnippet: true)
            let output = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                let program = try await snippet.build(source: coreSource, selection: lazy,
                    platform: .macOS, directory: directory, session: session, process: process)
                return try await process.run(program.executable.path, [], directory: directory)
            }
            #expect(output.hasPrefix("22 "))
            #expect(output.hasSuffix("\nmissing\nfalse\n"))
        }
        let helper = root.appendingPathComponent("Helper")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loader = root.appendingPathComponent("Loader.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #include <dlfcn.h>
        @interface NSObject (PreviewValues)
        -(int)previewCategoryValue;
        -(int)runtimeValue;
        @end
        int main(int argc, char **argv) {
            @autoreleasepool {
                void *image = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
                if (!image) { fputs(dlerror(), stderr); return 1; }
                Class token = NSClassFromString(@"HostedStaticResourceToken");
                if (!token) return 3;
                NSBundle *owner = [NSBundle bundleForClass:token];
                puts(owner.bundleIdentifier.UTF8String ?: "<missing>");
                puts([[NSString alloc] initWithContentsOfURL:[owner URLForResource:@"Marker" withExtension:@"txt"]
                    encoding:NSUTF8StringEncoding error:nil].UTF8String ?: "<missing>");
                puts(owner.bundleURL.URLByResolvingSymlinksInPath.path.UTF8String);
                if (argc > 3) return 0;
                int (*value)(void) = dlsym(image, "static_preview_value");
                int (*host)(void) = dlsym(image, "app_host_value");
                Class runtime = NSClassFromString(@"PreviewRuntimeOnly");
                BOOL category = [NSObject instancesRespondToSelector:@selector(previewCategoryValue)];
                if (!value || !host || !runtime || category != (strcmp(argv[2], "1") == 0)) return 2;
                puts(NSBundle.mainBundle.bundleIdentifier.UTF8String);
                puts([[NSString alloc] initWithContentsOfURL:[NSBundle.mainBundle URLForResource:@"Marker" withExtension:@"txt"]
                    encoding:NSUTF8StringEncoding error:nil].UTF8String);
                printf("%d %d %d %d\\n", value(), host(), category ? [NSObject.new previewCategoryValue] : 0, [[runtime new] runtimeValue]);
            }
        }
        """.utf8).write(to: loader)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-framework", "Foundation", loader.path,
            "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])
        let baseline = try await process.run(helper.appendingPathComponent("XcodeMCPPreviewRenderer").path,
            [appImage.path, forceLoad ? "1" : "0", "baseline"],
            environment: ["DYLD_LIBRARY_PATH": support.deletingLastPathComponent().path])
        #expect(baseline == "dev.lynnswap.StaticHost\nhost resource\n\(appURL.resolvingSymlinksInPath().path)\n")
        let output = root.appendingPathComponent("Preview, Staging")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let staged = output.appendingPathComponent("Preview.app")
        let products = try NativePreviewStaging.prepareApp(product: appURL, helper: helper, app: staged, platform: .macOS,
            staticProduct: true)
        let linked = try await NativePreviewStaging.linkStaticProduct(hosted.source, host: hosted.host, in: staged, products: products, platform: .macOS, process: process)
        #expect(try FileManager.default.contentsOfDirectory(atPath: debugSymbols.path) == [appImage.lastPathComponent + ".dSYM"])
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [hosted.source], targets: [target, app],
            platform: .macOS, in: products, linkedImages: [try #require(hosted.source.outputURL).resolvingSymlinksInPath(): linked])
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: products)
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: products, process: process)
        let libraries = try NativePreviewStaging.registryLibraries(in: staged, previewLibraries: [linked.url])
        let paths = try NativePreviewStaging.libraryPaths(in: staged, previewLibraries: [linked.url], registryLibraries: libraries,
            sourceOutput: linked.url)
        #expect(paths == ["Contents/Frameworks/XcodeMCPPreviewSource.dylib"])
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", linked.url.path])
        #expect(!NativePreviewStaging.registryNames(in: symbols).isEmpty)
        try await NativePreviewStaging.signRenderer(in: staged, product: appURL, platform: .macOS,
            signing: ["--force", "--sign", "-"], process: process)
        _ = try await process.run("/usr/bin/codesign", ["--verify", "--strict", "--deep", staged.path])
        if forceLoad {
            #expect(try Data(contentsOf: staged.appendingPathComponent("Contents/MacOS/__preview.dylib")) == Data(contentsOf: preview))
        }
        let executable = staged.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer")
        #expect(try await process.run(executable.path, [linked.url.path, forceLoad ? "1" : "0"])
            == "dev.lynnswap.StaticHost\nhost resource\n\(staged.resolvingSymlinksInPath().path)\n"
                + "dev.lynnswap.StaticHost\nhost resource\n22 25 \(forceLoad ? 12 : 0) 13\n")
        for (file, original) in zip(protectedFiles, originals) { #expect(try Data(contentsOf: file) == original, "\(file.path)") }
        #expect(!FileManager.default.fileExists(atPath: staged.appendingPathComponent("Contents/Frameworks/FixtureKit.framework").path))
        if !forceLoad {
            // With the original timestamp, the incremental build can reuse both
            // the old archive and its client even after another scheme build.
            let timestamp = try #require(coreSource.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let revised = try String(contentsOf: coreSource, encoding: .utf8).replacingOccurrences(of: "{ 7 }", with: "{ 9 }")
            try revised.write(to: coreSource, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: coreSource.path)
            let failure = await #expect(throws: NativeRuntimeError.self) {
                try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                    _ = try await snippet.build(source: coreSource, selection: commandLine,
                        platform: .macOS, directory: directory, session: session, process: process)
                }
            }
            #expect(failure?.description.contains("modification date") == true)
        }
    }

    @Test func staticWidgetPreviewRetainsItsNativeExtensionHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("Container.app")
        let product = parent.appendingPathComponent("Contents/PlugIns/Widget.appex")
        let image = product.appendingPathComponent("Contents/MacOS/Widget.debug.dylib")
        let executable = product.appendingPathComponent("Contents/MacOS/Widget")
        let existing = parent.appendingPathComponent("Contents/Frameworks/Existing.framework/Existing")
        let dependency = root.appendingPathComponent("Products/PreviewOnly.framework/PreviewOnly")
        let leaf = root.appendingPathComponent("Products/libPreviewLeaf.dylib")
        let archive = root.appendingPathComponent("StaticWidget.a")
        for (bundle, name, type) in [(parent, "Container", "APPL"), (product, "Widget", "XPC!")] {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            var info: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap." + name, "CFBundleExecutable": name,
                                     "CFBundleName": name, "CFBundlePackageType": type]
            if type == "XPC!" { info["NSExtension"] = ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"] }
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            try Data((name + " resource").utf8).write(to: bundle.appendingPathComponent("Contents/Resources/Marker.txt"))
        }
        for binary in [existing, dependency] {
            let resources = binary.deletingLastPathComponent().appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "dev.lynnswap." + binary.lastPathComponent,
                        "CFBundleExecutable": binary.lastPathComponent, "CFBundlePackageType": "FMWK"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: resources.appendingPathComponent("Info.plist"))
            try Data((binary.lastPathComponent + " resource").utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        }
        let leafCode = root.appendingPathComponent("Leaf.c")
        try Data("int preview_leaf_value(void) { return 5; }".utf8).write(to: leafCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", leafCode.path,
            "-install_name", "@rpath/libPreviewLeaf.dylib", "-o", leaf.path])
        for (binary, token, function, value) in [(existing, "NativeExistingToken", "existing_value", "11"),
                                                (dependency, "NativePreviewOnlyToken", "preview_dependency_value", "13 + preview_leaf_value()")] {
            let code = root.appendingPathComponent(binary.lastPathComponent + ".m")
            try Data("""
            #import <Foundation/Foundation.h>
            extern int preview_leaf_value(void);
            @interface \(token) : NSObject @end
            @implementation \(token) @end
            int \(function)(void) { return \(value); }
            """.utf8).write(to: code)
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", "-framework", "Foundation", code.path,
                "-install_name", "@rpath/\(binary.lastPathComponent).framework/\(binary.lastPathComponent)",
                "-Wl,-headerpad_max_install_names", "-o", binary.path] + (binary == dependency ? [leaf.path] : []))
        }
        let coreCode = root.appendingPathComponent("Core.m")
        let coreObject = root.appendingPathComponent("Core.o")
        let previewCode = root.appendingPathComponent("PreviewValue.c")
        let previewObject = root.appendingPathComponent("PreviewValue.o")
        let source = root.appendingPathComponent("WidgetPreview.swift")
        let registryObject = root.appendingPathComponent("WidgetPreview.o")
        try Data("""
        #import <Foundation/Foundation.h>
        @interface NativeWidgetToken : NSObject @end
        @implementation NativeWidgetToken @end
        int static_core_value(void) { return 7; }
        """.utf8).write(to: coreCode)
        try Data("""
        __asm__(".linker_option \\\"-framework\\\", \\\"PreviewOnly\\\"");
        extern int preview_dependency_value(void);
        int static_preview_value(void) { return preview_dependency_value() + 3; }
        """.utf8).write(to: previewCode)
        for (code, object) in [(coreCode, coreObject), (previewCode, previewObject)] {
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", code.path, "-o", object.path])
        }
        try Data("import SwiftUI\n#Preview { Text(\"Static widget preview\") }\n".utf8).write(to: source)
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-module-name", "StaticWidget", "-target",
            NativePreviewPlatform.macOS.triple, "-F", dependency.deletingLastPathComponent().deletingLastPathComponent().path,
            "-L", leaf.deletingLastPathComponent().path, source.path, "-o", registryObject.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compileCommand)
        let archiveCommand = ["libtool", "-static", coreObject.path, previewObject.path, registryObject.path, "-o", archive.path]
        try await previewBinaryOutput("/usr/bin/xcrun", archiveCommand)
        let sourceTarget = NativePreviewBuild.Target(moduleName: "StaticWidget", buildableName: archive.lastPathComponent,
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: archiveCommand,
            linkerWorkingDirectory: root.path, objects: [(coreObject, []), (previewObject, []), (registryObject, [source])],
            debugDylibEnabled: false, isRunnable: false, compilerCommand: .init(arguments: compileCommand, workingDirectory: root))
        let hostCode = root.appendingPathComponent("Widget.m")
        let hostObject = root.appendingPathComponent("Widget.o")
        try Data("""
        #import <Foundation/Foundation.h>
        extern int static_core_value(void), existing_value(void);
        int widget_host_value(void) { return static_core_value() + existing_value(); }
        """.utf8).write(to: hostCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-c", hostCode.path, "-o", hostObject.path])
        let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "clang"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let swiftLibraries = URL(filePath: compiler).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib/swift/macosx")
        let hostCommand = [compiler, "-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk, "-dynamiclib", "-fobjc-link-runtime",
            hostObject.path, archive.path, "-framework", "Foundation", "-F", existing.deletingLastPathComponent().deletingLastPathComponent().path,
            "-framework", "Existing", "-L" + swiftLibraries.path, "-L/usr/lib/swift", "-install_name", "@rpath/Widget.debug.dylib",
            "-Wl,-no_adhoc_codesign", "-o", image.path]
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developer)), artifacts: root)
        _ = try await process.run(compiler, Array(hostCommand.dropFirst()), directory: root)
        let host = NativePreviewBuild.Target(moduleName: "Widget", buildableName: "Widget.appex", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: hostCommand, linkerWorkingDirectory: root.path,
            objects: [(hostObject, [])], debugDylibEnabled: true, isRunnable: false)
        let loader = root.appendingPathComponent("WidgetStub.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #include <dlfcn.h>
        extern int widget_host_value(void);
        int main(void) {
            @autoreleasepool {
                int (*preview)(void) = dlsym(RTLD_DEFAULT, "static_preview_value");
                NSMutableDictionary *result = [@{@"hostValue": @(widget_host_value()),
                    @"previewValue": preview ? @(preview()) : NSNull.null} mutableCopy];
                for (NSString *name in @[@"main", @"NativeWidgetToken", @"NativeExistingToken", @"NativePreviewOnlyToken"]) {
                    Class token = NSClassFromString(name);
                    NSBundle *bundle = [name isEqualToString:@"main"] ? NSBundle.mainBundle : token ? [NSBundle bundleForClass:token] : nil;
                    if (!bundle) continue;
                    result[name] = @{@"identifier": bundle.bundleIdentifier ?: NSNull.null,
                        @"path": bundle.bundleURL.URLByResolvingSymlinksInPath.path,
                        @"resource": [[NSString alloc] initWithContentsOfURL:[bundle URLForResource:@"Marker" withExtension:@"txt"]
                            encoding:NSUTF8StringEncoding error:nil] ?: NSNull.null};
                }
                NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
                fwrite(data.bytes, 1, data.length, stdout);
            }
        }
        """.utf8).write(to: loader)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-framework", "Foundation", loader.path, image.path,
            "-Wl,-rpath,@executable_path", "-Wl,-rpath,@executable_path/../../../../Frameworks", "-o", executable.path])
        let parentCode = root.appendingPathComponent("Container.c")
        try Data("int main(void) { return 0; }".utf8).write(to: parentCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", parentCode.path,
            "-o", parent.appendingPathComponent("Contents/MacOS/Container").path])
        for binary in [leaf, dependency.deletingLastPathComponent(), existing.deletingLastPathComponent(), image] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", binary.path])
        }
        let entitlements = root.appendingPathComponent("Entitlements.plist")
        try PropertyListSerialization.data(fromPropertyList: ["com.apple.security.get-task-allow": true], format: .xml, options: 0)
            .write(to: entitlements)
        for bundle in [product, parent] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", "--entitlements", entitlements.path, bundle.path])
        }
        let originalSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", image.path])
        #expect(!originalSymbols.contains("_static_preview_value"))
        #expect(NativePreviewStaging.registryNames(in: originalSymbols).isEmpty)
        let baseline = try await process.run(executable.path, [])
        let files = try #require(FileManager.default.enumerator(at: parent, includingPropertiesForKeys: [.isRegularFileKey]))
        let protectedFiles = try files.compactMap { $0 as? URL }.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            + [archive, dependency, leaf]
        let originalBytes = try protectedFiles.map { try Data(contentsOf: $0) }
        let staged = try await NativePreviewStaging.prepareNativeExtension(source: sourceTarget, host: host, containingApp: parent,
            in: root.appendingPathComponent("NativePreview"), targets: [sourceTarget, host], platform: .macOS, process: process)
        let stagedProduct = staged.appendingPathComponent("Contents/PlugIns/Widget.appex")
        let stagedImage = stagedProduct.appendingPathComponent("Contents/MacOS/Widget.debug.dylib")
        let augmented = try await process.run(stagedProduct.appendingPathComponent("Contents/MacOS/Widget").path, [])
        for (output, app, hasPreview) in [(baseline, parent, false), (augmented, staged, true)] {
            let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
            #expect(result["hostValue"] as? Int == 18)
            if hasPreview { #expect(result["previewValue"] as? Int == 21) }
            else { #expect(result["previewValue"] is NSNull) }
            for key in ["main", "NativeWidgetToken"] {
                let bundle = try #require(result[key] as? [String: Any])
                #expect(bundle["identifier"] as? String == "dev.lynnswap.Widget")
                #expect(bundle["path"] as? String == app.appendingPathComponent("Contents/PlugIns/Widget.appex").resolvingSymlinksInPath().path)
                #expect(bundle["resource"] as? String == "Widget resource")
            }
            let existingBundle = try #require(result["NativeExistingToken"] as? [String: Any])
            #expect(existingBundle["identifier"] as? String == "dev.lynnswap.Existing")
            #expect(existingBundle["path"] as? String == app.appendingPathComponent("Contents/Frameworks/Existing.framework").resolvingSymlinksInPath().path)
            #expect(existingBundle["resource"] as? String == "Existing resource")
            if hasPreview {
                let previewBundle = try #require(result["NativePreviewOnlyToken"] as? [String: Any])
                #expect(previewBundle["identifier"] as? String == "dev.lynnswap.PreviewOnly")
                #expect(previewBundle["resource"] as? String == "PreviewOnly resource")
                let path = try #require(previewBundle["path"] as? String)
                var relationship: FileManager.URLRelationship = .other
                try unsafe FileManager.default.getRelationship(&relationship,
                    ofDirectoryAt: app.appendingPathComponent("Contents/Frameworks/PreviewDependencies"), toItemAt: URL(filePath: path))
                #expect(relationship == .contains)
            } else { #expect(result["NativePreviewOnlyToken"] == nil) }
        }
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", stagedImage.path])
        #expect(symbols.contains("_static_preview_value"))
        #expect(!NativePreviewStaging.registryNames(in: symbols).isEmpty)
        #expect(try NativePreviewBinary.dynamicLibrary(at: stagedImage)?.identifier == "@rpath/Widget.debug.dylib")
        #expect(try NativePreviewBinary.matches(executable, stagedProduct.appendingPathComponent("Contents/MacOS/Widget")))
        for bundle in [stagedProduct, staged] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
            let output = try await process.run("/usr/bin/codesign", ["-d", "--entitlements", ":-", bundle.path])
            let preserved = try #require(unsafe PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil) as? [String: Any])
            #expect(preserved["com.apple.security.get-task-allow"] as? Bool == true)
        }
        for (file, original) in zip(protectedFiles, originalBytes) { #expect(try Data(contentsOf: file) == original, "\(file.path)") }
    }

    @Test func staticFrameworkSidecarRetainsCodeAndStagesItsDynamicDependency() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Framework's folder \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("FixtureKit.framework")
        let binary = framework.appendingPathComponent("FixtureKit")
        let resources = framework.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.StaticFixtureKit",
            "CFBundleExecutable": "FixtureKit", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        try Data("static resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        let support = root.appendingPathComponent("Vendor/libSupport.dylib")
        try await compilePreviewLibrary(at: support, value: 21, platform: .macOS, installName: "@rpath/libSupport.dylib")
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", support.path])
        let frameworkSearchPath = root.appendingPathComponent("FrameworkVendor")
        let dependency = frameworkSearchPath.appendingPathComponent("Dependency.framework")
        let dependencyBinary = dependency.appendingPathComponent("Dependency")
        let dependencyModule = dependency.appendingPathComponent("Modules/Dependency.swiftmodule")
        try FileManager.default.createDirectory(at: dependencyModule, withIntermediateDirectories: true)
        let dependencyResources = dependency.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: dependencyResources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.Dependency",
            "CFBundleExecutable": "Dependency", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
            .write(to: dependencyResources.appendingPathComponent("Info.plist"))
        let dependencyCode = root.appendingPathComponent("Dependency.swift")
        try Data("public func dependencyValue() -> Int32 { 10 }".utf8).write(to: dependencyCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "swiftc", "-emit-library", "-emit-module",
            "-module-name", "Dependency", "-target", NativePreviewPlatform.macOS.triple, dependencyCode.path,
            "-emit-module-path", dependencyModule.appendingPathComponent("arm64-apple-macos.swiftmodule").path,
            "-Xlinker", "-install_name", "-Xlinker", "@rpath/Dependency.framework/Dependency", "-o", dependencyBinary.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", dependency.path])
        let staticCode = root.appendingPathComponent("StaticDependency.cpp")
        let staticObject = root.appendingPathComponent("StaticDependency.o")
        let staticFramework = frameworkSearchPath.appendingPathComponent("StaticDependency.framework")
        let staticModule = staticFramework.appendingPathComponent("Modules/StaticDependency.swiftmodule")
        try FileManager.default.createDirectory(at: staticModule, withIntermediateDirectories: true)
        let staticArchive = staticFramework.appendingPathComponent("StaticDependency")
        try Data("""
        #include <string>
        extern "C" int archive_dependency_value(void) { return (int)std::string("x").size(); }
        """.utf8).write(to: staticCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang++", "-target", NativePreviewPlatform.macOS.triple,
            "-fsanitize=address", "-c", staticCode.path, "-o", staticObject.path])
        let staticSwiftCode = root.appendingPathComponent("StaticDependency.swift")
        let staticSwiftObject = root.appendingPathComponent("StaticDependencySwift.o")
        try Data("""
        @_silgen_name("archive_dependency_value") func archiveValue() -> Int32
        public func staticDependencyValue() -> Int32 { archiveValue() }
        """.utf8).write(to: staticSwiftCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "swiftc", "-parse-as-library", "-c", "-emit-module",
            "-module-name", "StaticDependency", "-target", NativePreviewPlatform.macOS.triple, staticSwiftCode.path,
            "-emit-module-path", staticModule.appendingPathComponent("arm64-apple-macos.swiftmodule").path,
            "-o", staticSwiftObject.path])
        try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", staticObject.path, staticSwiftObject.path,
            "-o", staticArchive.path])
        let code = root.appendingPathComponent("StaticSource.c")
        let object = root.appendingPathComponent("StaticSource.o")
        // Model the compiler autolink directives that survive in a static archive until its final image is linked.
        try Data("""
        __asm__(".linker_option \\\"-lSupport\\\"");
        int main(void) { return 91; }
        """.utf8).write(to: code)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target", NativePreviewPlatform.macOS.triple,
            "-c", code.path, "-o", object.path])
        let swiftCode = root.appendingPathComponent("StaticSource.swift")
        let swiftObject = root.appendingPathComponent("StaticSwiftSource.o")
        try Data("""
        import Foundation
        import Dependency
        import StaticDependency
        @objc(StaticResourceToken) public final class StaticResourceToken: NSObject {}
        @_silgen_name("preview_fixture_value") func supportValue() -> Int32
        @_cdecl("static_preview_value") public func staticPreviewValue() -> Int32 {
            dependencyValue() + supportValue() + staticDependencyValue()
        }
        """.utf8).write(to: swiftCode)
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-target", NativePreviewPlatform.macOS.triple,
            "-F", frameworkSearchPath.path, swiftCode.path, "-o", swiftObject.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compileCommand)
        // Xcode's archive command keeps its Products -L but has no framework link step or -F.
        let command = ["libtool", "-static", "-L" + root.path, "-L" + support.deletingLastPathComponent().path,
            object.path, swiftObject.path, staticArchive.path,
            "-o", binary.path]
        try await previewBinaryOutput("/usr/bin/xcrun", command)
        let target = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: command,
            linkerWorkingDirectory: root.path, objects: [(object, [code])], debugDylibEnabled: false, isRunnable: false,
            compilerCommand: .init(arguments: compileCommand, workingDirectory: root), enableAddressSanitizer: true)
        let additionalInputs = try NativePreviewStaging.staticLinkInputs(for: [target])
        #expect(!additionalInputs.files.contains(staticArchive))
        let original = try Data(contentsOf: binary)
        let originalSupport = try Data(contentsOf: support)
        let originalDependency = try Data(contentsOf: dependencyBinary)
        let originalStaticDependency = try Data(contentsOf: staticArchive)
        let helper = root.appendingPathComponent("Helper")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loader = root.appendingPathComponent("Loader.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #include <dlfcn.h>
        #include <objc/runtime.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        int main(int argc, char **argv) {
            @autoreleasepool {
                if (!dlsym(RTLD_DEFAULT, "__asan_init") || !getenv("ASAN_OPTIONS") ||
                    strcmp(getenv("ASAN_OPTIONS"), "color=never:external_symbolizer_path='':abort_on_error=1")) return 2;
                void *image = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
                if (!image) { fputs(dlerror(), stderr); return 1; }
                int (*value)(void) = dlsym(image, "static_preview_value");
                if (!value) { fputs(dlerror(), stderr); return 1; }
                Class token = NSClassFromString(@"StaticResourceToken");
                if (!token) { fputs("Source class was not loaded", stderr); return 1; }
                NSBundle *owner = [NSBundle bundleForClass:token];
                NSDictionary *record = @{
                    @"value": @(value()),
                    @"ownerURL": owner.bundleURL.path,
                    @"ownerIdentifier": owner.bundleIdentifier ?: NSNull.null,
                    @"markerURL": [owner URLForResource:@"Marker" withExtension:@"txt"].path ?: NSNull.null,
                    @"mainIdentifier": NSBundle.mainBundle.bundleIdentifier ?: NSNull.null,
                    @"mainURL": NSBundle.mainBundle.bundleURL.path,
                    @"imagePath": [NSString stringWithUTF8String:class_getImageName(token)]
                };
                NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
                fwrite(data.bytes, 1, data.length, stdout);
                return 0;
            }
        }
        """.utf8).write(to: loader)
        let executable = helper.appendingPathComponent("XcodeMCPPreviewRenderer")
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", "-fobjc-arc",
            "-framework", "Foundation", loader.path, "-o", executable.path])
        let helperBytes = try Data(contentsOf: executable)
        let app = root.appendingPathComponent("Staged/Preview.app")
        let agent = try previewAgent(in: root, helper: helper)
        try FileManager.default.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: false)
        let products = try NativePreviewStaging.prepareApp(product: agent, sourceProduct: framework, helper: helper, app: app, platform: .macOS,
            staticProduct: true)
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developer)), artifacts: root)
        let linked = try await NativePreviewStaging.linkStaticProduct(target, in: app, products: products, platform: .macOS, process: process)
        let image = linked.url
        let runtime = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang",
            "-print-file-name=libclang_rt.asan_osx_dynamic.dylib"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let nativeEnvironment = [
            "ASAN_OPTIONS": "color=never:external_symbolizer_path='':abort_on_error=1",
            "DYLD_INSERT_LIBRARIES": runtime,
        ]
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [target], targets: [target], platform: .macOS,
            in: products, linkedImages: [try #require(target.outputURL).resolvingSymlinksInPath(): linked], environment: nativeEnvironment)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: products)
        let libraries = try NativePreviewStaging.registryLibraries(in: app, previewLibraries: [image], products: products)
        #expect(libraries.contains { $0.lastPathComponent == dependencyBinary.lastPathComponent })
        _ = try NativePreviewBinary.previewSymbols(in: libraries)
        let paths = try NativePreviewStaging.libraryPaths(in: app, previewLibraries: [image], registryLibraries: libraries,
            sourceOutput: image, products: products)
        #expect(paths == ["../Products/" + products.lastPathComponent + "/XcodeMCPPreviewSource.dylib"])
        #expect(try NativePreviewStaging.programLibraries(previewLibraries: libraries, output: image) == [image.resolvingSymlinksInPath()])
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", image.path]).split(whereSeparator: \.isNewline)
        #expect(symbols.contains("_static_preview_value"))
        #expect(symbols.contains("_main"))
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: products, process: process)
        let stagedExecutable = NativePreviewPlatform.macOS.executableDirectory(in: app).appendingPathComponent(executable.lastPathComponent)
        let helperIdentifier = try #require(Bundle(url: agent)?.bundleIdentifier)
        let text = try await process.run(stagedExecutable.path, [app.appendingPathComponent(paths[0]).path], environment: nativeEnvironment)
        let record = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(record["value"] as? Int == 32)
        #expect(record["ownerIdentifier"] is NSNull)
        #expect(record["markerURL"] is NSNull)
        let ownerURL = URL(filePath: try #require(record["ownerURL"] as? String))
        #expect(ownerURL.resolvingSymlinksInPath().path == products.resolvingSymlinksInPath().path)
        #expect(record["mainIdentifier"] as? String == helperIdentifier)
        let mainURL = URL(filePath: try #require(record["mainURL"] as? String))
        #expect(mainURL.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path)
        let imageURL = URL(filePath: try #require(record["imagePath"] as? String))
        #expect(imageURL.resolvingSymlinksInPath().path == image.resolvingSymlinksInPath().path)
        #expect(try Data(contentsOf: stagedExecutable) == helperBytes)
        #expect(try Data(contentsOf: binary) == original)
        #expect(try Data(contentsOf: support) == originalSupport)
        #expect(try Data(contentsOf: dependencyBinary) == originalDependency)
        #expect(try Data(contentsOf: staticArchive) == originalStaticDependency)
        let stagedFramework = products.appendingPathComponent(framework.lastPathComponent)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--strict", image.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--strict", stagedFramework.path])
        #expect(try Data(contentsOf: stagedFramework.appendingPathComponent("FixtureKit")) == original)
        #expect(try String(contentsOf: stagedFramework.appendingPathComponent("Resources/Marker.txt"), encoding: .utf8) == "static resource")

        let installedApp = root.appendingPathComponent("Installed/Preview.app")
        try FileManager.default.createDirectory(at: installedApp.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: app, to: installedApp)
        try FileManager.default.copyItem(at: products.deletingLastPathComponent(),
            to: installedApp.deletingLastPathComponent().appendingPathComponent("Products"))
        try NativePreviewStaging.removeStagedApp(app)
        let installedExecutable = NativePreviewPlatform.macOS.executableDirectory(in: installedApp).appendingPathComponent(executable.lastPathComponent)
        let installedText = try await process.run(installedExecutable.path,
            [installedApp.appendingPathComponent(paths[0]).path], environment: nativeEnvironment)
        let installed = try #require(JSONSerialization.jsonObject(with: Data(installedText.utf8)) as? [String: Any])
        #expect(installed["value"] as? Int == 32)
        #expect(installed["ownerIdentifier"] is NSNull)
        #expect(installed["mainIdentifier"] as? String == helperIdentifier)
        let installedOwner = URL(filePath: try #require(installed["ownerURL"] as? String))
        #expect(installedOwner.resolvingSymlinksInPath().path == installedApp.deletingLastPathComponent()
            .appendingPathComponent("Products/" + products.lastPathComponent).resolvingSymlinksInPath().path)
        #expect(!FileManager.default.fileExists(atPath: products.deletingLastPathComponent().path))
        let rebuiltFramework = root.appendingPathComponent("OtherDestination/FixtureKit.framework")
        try FileManager.default.createDirectory(at: rebuiltFramework.deletingLastPathComponent(), withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: framework, to: rebuiltFramework)
        let refreshedProducts = try NativePreviewStaging.prepareApp(product: agent, sourceProduct: rebuiltFramework, helper: helper, app: app, platform: .macOS,
            staticProduct: true)
        #expect(!FileManager.default.fileExists(atPath: image.path))
        #expect(try Data(contentsOf: refreshedProducts.appendingPathComponent("FixtureKit.framework/FixtureKit")) == original)
    }

    enum ArchiveLinkKind: CaseIterable {
        case dynamicDependency, objectDependency, hostedObject
    }

    @Test(arguments: ArchiveLinkKind.allCases)
    func staticProductsRetainArchiveMembersNeededByTheirClients(kind: ArchiveLinkKind) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = NativePreviewSession(directory: root, artifactsRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let products = root.appendingPathComponent("Staged/Products")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        let baseDependency = root.appendingPathComponent("BaseDependency.o")
        let baseSource = root.appendingPathComponent("BaseSource.o")
        let dependencyObject = root.appendingPathComponent("Dependency-part.o")
        let sourceObject = root.appendingPathComponent("Source-part.o")
        for (object, body) in [
            (baseDependency, "int base_dependency_value(void) { return 4; }"),
            (baseSource, "int base_source_value(void) { return 7; }"),
            (dependencyObject, "extern int base_dependency_value(void); int dependency_value(void) { return base_dependency_value(); }"),
            (sourceObject, "extern int base_source_value(void), dependency_value(void); int source_value(void) { return base_source_value() + dependency_value(); }"),
        ] {
            let code = object.appendingPathExtension("c")
            try Data(body.utf8).write(to: code)
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target",
                NativePreviewPlatform.macOS.triple, "-c", code.path, "-o", object.path])
        }
        let archive = root.appendingPathComponent("Base.a")
        let archiveCommand = ["libtool", "-static", baseDependency.path, baseSource.path, "-o", archive.path]
        try await previewBinaryOutput("/usr/bin/xcrun", archiveCommand)
        let base = NativePreviewBuild.Target(moduleName: "Base", buildableName: "Base.a", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: archiveCommand, linkerWorkingDirectory: root.path,
            objects: [(baseDependency, []), (baseSource, [])], debugDylibEnabled: false, isRunnable: false)
        let dynamicDependency = kind == .dynamicDependency
        let dependencyOutput = root.appendingPathComponent(dynamicDependency ? "Dependency.dylib" : "Dependency.o")
        var dependencyCommand = ["clang", "-target", NativePreviewPlatform.macOS.triple]
            + (dynamicDependency ? ["-dynamiclib"] : ["-r", "-nostdlib"])
        let swift = root.appendingPathComponent("ReadSource.swift")
        let registration = root.appendingPathComponent("Registration.a")
        let competing = root.appendingPathComponent("Competing.a")
        var objects: [(file: URL, sources: Set<URL>)] = [(dependencyObject, [dependencyObject.appendingPathExtension("c")])]
        var compile: [String] = []
        if kind == .hostedObject {
            try Data("int additional_value(void); int linked_value(void); void __llvm_profile_reset_counters(void);".utf8)
                .write(to: root.appendingPathComponent("Extra.h"))
            try Data(#"module Extra { header "Extra.h" link "Extra" link "Linked" export * }"#.utf8)
                .write(to: root.appendingPathComponent("module.modulemap"))
            for (library, body) in [
                (registration, "extern int puts(const char *); __attribute__((constructor)) static void start(void) { puts(\"registered\"); }"),
                (competing, "int base_dependency_value(void) { return 13; }"),
                (root.appendingPathComponent("libExtra.a"), "int additional_value(void) { return 19; }"),
            ] {
                let code = library.appendingPathExtension("c")
                let member = library.appendingPathExtension("o")
                try Data(body.utf8).write(to: code)
                try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target",
                    NativePreviewPlatform.macOS.triple, "-c", code.path, "-o", member.path])
                try await previewBinaryOutput("/usr/bin/xcrun", ["libtool", "-static", member.path, "-o", library.path])
            }
            dependencyCommand = ["swiftc", "-target", NativePreviewPlatform.macOS.triple,
                "-Xclang-linker", "-serialize-diagnostics", "-Xlinker", "-r", "-Xclang-linker", root.appendingPathComponent("Dependency.dia").path,
                "-Xclang-linker", "-nostdlib", "-L", root.path]
            let object = root.appendingPathComponent("ReadSource.o")
            let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "swift-frontend"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try Data(#"@_silgen_name("source_value") func readSource() -> Int32"#.utf8).write(to: swift)
            compile = [compiler, "-frontend", "-c", "-target", NativePreviewPlatform.macOS.triple, "-sdk", sdk,
                "-parse-as-library", "-module-name", "Dependency", "-I", root.path, "-primary-file", swift.path, "-o", object.path]
            try await previewBinaryOutput(compiler, Array(compile.dropFirst()))
            objects.append((object, [swift]))
        }
        let dependencyInputs = root.appendingPathComponent("Dependency.LinkFileList")
        let dependencyMap = root.appendingPathComponent("Dependency.map")
        let dependencyInfo = root.appendingPathComponent("Dependency.dat")
        if kind == .hostedObject {
            try objects.map(\.file.path).joined(separator: "\n").write(to: dependencyInputs, atomically: true, encoding: .utf8)
            dependencyCommand += ["-Xlinker", "-filelist", "-Xlinker", dependencyInputs.path,
                "-Xlinker", "-force_load",
                "-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl,-map," + dependencyMap.path,
                "-Xlinker", registration.path, "-Xlinker", "-rpath", "-Xclang-linker", root.path,
                "-Xclang-linker", "-Xlinker", "-Xcc", "-DFIXTURE", "-Xclang-linker", "-dependency_info",
                "-Xclang-linker", "-Xlinker", "-Xcc", "-DCLIENT", "-Xclang-linker", dependencyInfo.path,
                competing.path, "-Xclang-linker", "-Xarch_arm64", "-Xclang-linker", "-Wl," + archive.path,
                "-Xcc", "-L" + root.path]
        } else {
            dependencyCommand += objects.map(\.file.path) + [archive.path]
        }
        dependencyCommand += ["-o", dependencyOutput.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + dependencyCommand)
        let installation = try await previewInstallation()
        var dependency = NativePreviewBuild.Target(moduleName: "Dependency", buildableName: dependencyOutput.lastPathComponent,
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: dependencyCommand,
            linkerWorkingDirectory: root.path, objects: objects,
            debugDylibEnabled: false, isRunnable: false, compilerCommand: .init(arguments: compile, workingDirectory: root), dependencies: kind == .hostedObject ? [] : [base])
        try await dependency.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
        let sourceOutput = root.appendingPathComponent("Source.o")
        let fileList = root.appendingPathComponent("Source.LinkFileList")
        try (sourceObject.path + "\n").write(to: fileList, atomically: true, encoding: .utf8)
        let sourceCommand = ["clang", "-r", "-nostdlib", "-target", NativePreviewPlatform.macOS.triple,
            "-filelist", fileList.path, "-o", sourceOutput.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + sourceCommand)
        let source = NativePreviewBuild.Target(moduleName: "Source", buildableName: "Source.o", sdkRoot: "macosx",
            sdkVariant: nil, architecture: "arm64", linkCommandLine: sourceCommand, linkerWorkingDirectory: root.path,
            objects: [(sourceObject, [sourceObject.appendingPathExtension("c")])],
            debugDylibEnabled: false, isRunnable: false, dependencies: [base, dependency])
        let process = NativePreviewProcess(installation: installation, artifacts: root)
        let selectedSource: NativePreviewBuild.Target
        let selectedHost: NativePreviewBuild.Target?
        if kind == .hostedObject {
            let hostOutput = root.appendingPathComponent("Host.app/Contents/MacOS/Host.debug.dylib")
            try FileManager.default.createDirectory(at: hostOutput.deletingLastPathComponent(), withIntermediateDirectories: true)
            let compiler = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "clang"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let hostObject = root.appendingPathComponent("Host/ReadSource.o")
            try FileManager.default.createDirectory(at: hostObject.deletingLastPathComponent(), withIntermediateDirectories: true)
            let hostCompile = compile.dropLast() + [hostObject.path]
            _ = try await process.run(hostCompile[0], Array(hostCompile.dropFirst()))
            let vendor = root.appendingPathComponent("Vendor")
            try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
            let leaf = vendor.appendingPathComponent("libLeaf.a")
            let leafSource = vendor.appendingPathComponent("Leaf.c")
            let leafObject = vendor.appendingPathComponent("Leaf.o")
            try Data("int leaf_value(void) { return 6; }".utf8).write(to: leafSource)
            let clang = ["-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk, "-c"]
            _ = try await process.run(compiler, clang + [leafSource.path, "-o", leafObject.path])
            _ = try await process.xcrun(["libtool", "-static", leafObject.path, "-o", leaf.path])
            let linked = root.appendingPathComponent("Libraries/libLinked.a")
            try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
            let linkedSource = root.appendingPathComponent("Linked.c")
            let linkedObject = root.appendingPathComponent("Linked.o")
            try Data("extern int leaf_value(void); int linked_value(void) { return leaf_value(); }".utf8).write(to: linkedSource)
            _ = try await process.run(compiler, clang + ["-fsanitize=address", "-Xclang", "--linker-option=-lLeaf",
                linkedSource.path, "-o", linkedObject.path])
            let linkedCommand = ["libtool", "-static", "-L" + vendor.path, linkedObject.path, "-o", linked.path]
            _ = try await process.xcrun(linkedCommand)
            let linkedTarget = NativePreviewBuild.Target(moduleName: "Linked", buildableName: "libLinked.a", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: linkedCommand, linkerWorkingDirectory: root.path,
                objects: [(linkedObject, [linkedSource])], debugDylibEnabled: false, isRunnable: false, enableAddressSanitizer: true)
            let hostInputs = [hostObject.path, sourceOutput.path, registration.path, competing.path, dependencyOutput.path,
                              linked.path, archive.path, "-o", hostOutput.path]
            let command = [compiler, "-dynamiclib", "-target", NativePreviewPlatform.macOS.triple, "-isysroot", sdk] + hostInputs
            _ = try await process.run(command[0], Array(command.dropFirst()))
            let host = NativePreviewBuild.Target(moduleName: "Host", buildableName: "Host.app", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: command, linkerWorkingDirectory: root.path,
                objects: [(sourceObject, []), (hostObject, [swift])], debugDylibEnabled: true, isRunnable: true,
                compilerCommand: .init(arguments: Array(hostCompile), workingDirectory: root))
            var selection = try NativePreviewStaging.selectTarget([dependency, host], source: dependencyObject.appendingPathExtension("c"), platform: .macOS)
            let fallback = root.appendingPathComponent("Fallback")
            try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: archive, to: fallback.appendingPathComponent("libLeaf.a"))
            var later = base
            later.linkCommandLine += ["-L" + fallback.path]
            var unused = later
            unused.linkCommandLine = ["libtool", "-static", "-L" + fallback.path, competing.appendingPathExtension("o").path,
                "-o", competing.path]
            selection.dependencyTargets = [later, unused, linkedTarget]
            #expect(selection.source.outputURL == dependencyOutput)
            #expect(selection.host.outputURL == hostOutput)
            // A Clang-instrumented library can leave the sanitizer runtime to
            // the app's explicit driver flags instead of Xcode's scheme settings.
            var explicitHost = host
            explicitHost.linkCommandLine += ["-fsanitize=address", "-u", "_linked_value", "-L", vendor.path,
                "-Xarch_arm64", "-Wl,-L," + fallback.path]
            var instrumented = linkedTarget
            instrumented.enableAddressSanitizer = false
            var stable = host
            stable.linkCommandLine += ["-fsanitize=address", "-fsanitize-stable-abi"]
            var swiftStable = host
            swiftStable.linkCommandLine = ["swiftc", "-emit-library", "-target", NativePreviewPlatform.macOS.triple,
                "-sdk", sdk, "-sanitize=address", "-sanitize-stable-abi"] + hostInputs
            try await swiftStable.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            var implicit = host
            implicit.linkCommandLine.removeAll { $0 == linked.path }
            implicit.linkCommandLine += ["-L", root.path, "-fprofile-generate-cold-function-coverage=" + root.path]
            var optedOut = host
            optedOut.linkCommandLine += ["-fno-sanitize=address", "-fsanitize=undefined", "-fsanitize-trap=undefined"]
            // A second product describes the same object. Its settings must
            // not replace the provider when the host links that object directly.
            var direct = host
            direct.linkCommandLine = command.map { $0 == linked.path ? linkedObject.path : $0 }
            var other = instrumented
            other.linkCommandLine = ["libtool", "-static", linkedObject.path, "-o", root.appendingPathComponent("Other.a").path]
            _ = try await process.xcrun(other.linkCommandLine)
            let dormant = root.appendingPathComponent("Dormant.o")
            let dormantCommand = [compiler, "-target", NativePreviewPlatform.macOS.triple, "-r", "-nostdlib",
                "-L", fallback.path, competing.appendingPathExtension("o").path, "-o", dormant.path]
            _ = try await process.run(compiler, Array(dormantCommand.dropFirst()))
            let dormantTarget = NativePreviewBuild.Target(moduleName: "Dormant", buildableName: "Dormant.o", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: dormantCommand, linkerWorkingDirectory: root.path,
                objects: [], debugDylibEnabled: false, isRunnable: false)
            let wrapper = root.appendingPathComponent("Wrapper.a")
            let wrapperCommand = ["libtool", "-static", baseSource.path, dormant.path, linked.path, "-o", wrapper.path]
            _ = try await process.xcrun(wrapperCommand)
            let wrapperTarget = NativePreviewBuild.Target(moduleName: "Wrapper", buildableName: "Wrapper.a", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: wrapperCommand, linkerWorkingDirectory: root.path,
                objects: [(baseSource, [])], debugDylibEnabled: false, isRunnable: false)
            var merged = host
            merged.linkCommandLine = command.flatMap { $0 == linked.path ? [baseSource.path, wrapper.path] : [$0] } + ["-u", "_linked_value"]
            var partial = dependency
            partial.linkCommandLine = dependencyCommand.map {
                if $0 == "-filelist" { return dependencyObject.path }
                if $0 == dependencyInputs.path { return "-lReadSource.o" }
                return $0
            } + ["-Xclang-linker", "-Xlinker", "-Xclang-linker", linked.path]
            try await partial.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            var partialHost = host
            partialHost.linkCommandLine.removeAll { $0 == linked.path }
            let existing = root.appendingPathComponent("Existing.o")
            let existingMap = root.appendingPathComponent("Existing.map")
            let existingDiagnostics = root.appendingPathComponent("Existing.dia")
            let existingDatabase = root.appendingPathComponent("Existing.json")
            let existingDependencies = root.appendingPathComponent("Existing.d")
            let existingOptimizations = root.appendingPathComponent("Existing.opt.yaml")
            let generated = root.appendingPathComponent("Generated.cppm")
            let existingModule = root.appendingPathComponent("Existing.pcm")
            let existingCoverage = root.appendingPathComponent("Existing-Generated.gcno")
            let preprocessorDependencies = root.appendingPathComponent("FromPreprocessor.d")
            try Data("export module Generated;\nexport int generated() { return 1; }".utf8).write(to: generated)
            let statistics = root.appendingPathComponent("Statistics.txt")
            try Data("prior map".utf8).write(to: existingMap)
            let existingCommand = [compiler, "-target", NativePreviewPlatform.macOS.triple, "-r", "-nostdlib",
                "-Xarch_x86_64", "-all_load", wrapper.path, "-Xlinker", "-rpath", root.path, "-Xlinker", "-map",
                "-Xarch_arm64", "-Wl,-u,_linked_value", "-L", root.path, existingMap.path, "-fproc-stat-report=" + statistics.path,
                "-serialize-diagnostics", existingDiagnostics.path, "-Xarch_arm64", "-MJ" + existingDatabase.path,
                "-fno-integrated-as", "-Wa,-I," + root.path + ",-serialize-diagnostics", "-Xassembler", existingDiagnostics.path,
                generated.path, "-std=c++20", "-fcxx-modules", "-fmodule-output=" + existingModule.path,
                "-ftest-coverage", "-dumpdir", root.appendingPathComponent("Existing-").path,
                "-MMD", "-MF", existingDependencies.path, "-Wp,-MMD," + preprocessorDependencies.path, "-fsave-optimization-record",
                "-foptimization-record-file=" + existingOptimizations.path,
                "-o", existing.path]
            _ = try await process.run(compiler, Array(existingCommand.dropFirst()))
            try Data("prior diagnostics".utf8).write(to: existingDiagnostics)
            try Data("prior database".utf8).write(to: existingDatabase)
            try Data("prior dependencies".utf8).write(to: existingDependencies)
            try Data("prior preprocessor output".utf8).write(to: preprocessorDependencies)
            try Data("prior optimizations".utf8).write(to: existingOptimizations)
            try Data("prior module".utf8).write(to: existingModule)
            try Data("prior coverage".utf8).write(to: existingCoverage)
            let prelinked = NativePreviewBuild.Target(moduleName: "Existing", buildableName: "Existing.o", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: existingCommand, linkerWorkingDirectory: root.path,
                objects: [], debugDylibEnabled: false, isRunnable: false)
            var usingExisting = host
            usingExisting.linkCommandLine = command.flatMap { $0 == linked.path ? [wrapper.path, existing.path] : [$0] }
            var standalone = host
            standalone.linkCommandLine = command.map { $0 == linked.path ? existing.path : $0 } + ["-L", vendor.path, "-fsanitize=address"]
            var withoutList = wrapperTarget
            withoutList.linkCommandLine = ["libtool", "-static", "-filelist", "Removed.LinkFileList", "-o", wrapper.path]
            let transient = root.appendingPathComponent("Transient.o")
            let retained = root.appendingPathComponent("Retained.o")
            try FileManager.default.copyItem(at: baseSource, to: transient)
            let retainedCommand = [compiler, "-target", NativePreviewPlatform.macOS.triple, "-r", "-nostdlib",
                transient.path, linked.path, "-o", retained.path]
            _ = try await process.run(compiler, Array(retainedCommand.dropFirst()))
            try FileManager.default.removeItem(at: transient)
            var withoutIntermediate = prelinked
            withoutIntermediate.linkCommandLine = retainedCommand
            var usingRetained = host
            usingRetained.linkCommandLine = command.map { $0 == linked.path ? retained.path : $0 }
            let joined = root.appendingPathComponent("Joined.o")
            var combined = prelinked
            combined.linkCommandLine = [compiler, "-target", NativePreviewPlatform.macOS.triple, "-r", "-nostdlib",
                "-u", "_linked_value", sourceOutput.path, linked.path, "-o", joined.path]
            _ = try await process.run(compiler, Array(combined.linkCommandLine.dropFirst()))
            var first = source
            first.linkCommandLine += ["-L", vendor.path]
            var second = linkedTarget
            second.linkCommandLine = ["libtool", "-static", "-L", fallback.path, linkedObject.path, "-o", linked.path]
            var usingJoined = host
            usingJoined.linkCommandLine = command.filter { $0 != linked.path }.map { $0 == sourceOutput.path ? joined.path : $0 }
            let protectedFiles = [dependencyInputs, dependencyOutput, dependencyMap, dependencyInfo, hostOutput, existing, existingMap,
                                  existingDiagnostics, existingDatabase, existingDependencies, existingOptimizations,
                                  existingModule, existingCoverage, preprocessorDependencies, statistics, retained]
            let originals = try protectedFiles.map { try Data(contentsOf: $0) }
            for (context, code, expected) in [
                (selection, "import Extra\nprint(readSource(), additional_value(), linked_value())", "11 19 6"),
                (NativePreviewStaging.Selection(source: explicitHost, host: explicitHost, dependencyTargets: [instrumented]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: stable, host: stable), "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: swiftStable, host: swiftStable), "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: implicit, host: implicit, dependencyTargets: [linkedTarget]),
                    "import Extra\n__llvm_profile_reset_counters()\nprint(readSource(), linked_value())", "11 6"),
                (NativePreviewStaging.Selection(source: optedOut, host: optedOut, dependencyTargets: [linkedTarget]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: direct, host: direct, dependencyTargets: [linkedTarget, other]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: partial, host: partialHost, dependencyTargets: [linkedTarget]),
                    "import Extra\nprint(readSource(), linked_value())", "11 6"),
                (NativePreviewStaging.Selection(source: merged, host: merged, dependencyTargets: [linkedTarget, dormantTarget, wrapperTarget]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: usingExisting, host: usingExisting,
                    dependencyTargets: [prelinked, wrapperTarget, dormantTarget, linkedTarget]), "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: standalone, host: standalone, dependencyTargets: [prelinked, withoutList]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: usingRetained, host: usingRetained, dependencyTargets: [withoutIntermediate, linkedTarget]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: usingJoined, host: usingJoined, dependencyTargets: [combined, first, second]),
                    "print(readSource())", "11"),
                (NativePreviewStaging.Selection(source: host, host: host), "print(readSource())", "11"),
            ] {
                let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: swift.lastPathComponent,
                    codeSnippet: code, purpose: "Use the host's relocatable object", timeout: nil)
                let output = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                    let program = try await snippet.build(source: swift, selection: context,
                        platform: .macOS, directory: directory, session: session, process: process)
                    if [optedOut, stable, swiftStable].contains(where: { $0.linkCommandLine == context.host.linkCommandLine }) {
                        let libraries = try await process.xcrun(["otool", "-L", program.executable.path])
                        #expect(!libraries.contains("libclang_rt.ubsan"))
                        #expect(!libraries.contains("libclang_rt.asan"))
                    }
                    return try await process.run(program.executable.path, [], environment: program.environment, directory: directory)
                }
                #expect(output == "registered\n\(expected)\n")
            }
            // A constructor can disappear without causing an undefined symbol.
            let registrationObject = registration.appendingPathExtension("o")
            var stripped = host
            stripped.linkCommandLine = command.map { $0 == hostOutput.path ? root.appendingPathComponent("Stripped.dylib").path : $0 }
            stripped.linkCommandLine += [registrationObject.path, "-Xlinker", "-dependency_info", "-Xlinker",
                root.appendingPathComponent("Stripped.dat").path]
            _ = try await process.run(compiler, Array(stripped.linkCommandLine.dropFirst()))
            try FileManager.default.removeItem(at: registrationObject)
            let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: swift.lastPathComponent,
                codeSnippet: "print(readSource())", purpose: "Retain registration", timeout: nil)
            let failure = await #expect(throws: NativePipelineRequired.self) {
                try await NativePreviewTool.withStagedDirectory(in: root) { directory in
                    _ = try await snippet.build(source: swift, selection: .init(source: stripped, host: stripped),
                        platform: .macOS, directory: directory, session: session, process: process)
                }
            }
            #expect(failure?.reason?.contains(registrationObject.lastPathComponent) == true)
            for (file, original) in zip(protectedFiles, originals) { #expect(try Data(contentsOf: file) == original, "\(file.path)") }
            selectedSource = selection.source
            selectedHost = selection.host
        } else {
            selectedSource = source
            selectedHost = nil
        }
        let image = try await NativePreviewStaging.linkStaticProduct(selectedSource, host: selectedHost,
            in: root.appendingPathComponent("Staged/Preview.app"),
            products: products, platform: .macOS, process: process)
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-jU", image.url.path]).split(whereSeparator: \.isNewline)
        #expect(symbols.contains("_base_source_value"))
    }

    enum HostlessPackageKind: CaseIterable {
        case automatic, dynamicDependency, dynamicSource, staticFrameworkDependency
    }

    @Test(arguments: HostlessPackageKind.allCases)
    func hostlessPackageObjectsRetainTheirAgentAndResourceOwners(kind: HostlessPackageKind) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let nativeProducts = root.appendingPathComponent("Build/Products/Debug")
        try FileManager.default.createDirectory(at: nativeProducts, withIntermediateDirectories: true)
        let installation = try await previewInstallation()
        var targets: [NativePreviewBuild.Target] = []
        var resourceURLs: [URL] = []
        let frameworkSupport = kind != .automatic
        let privateSupport = root.appendingPathComponent("Private/libPrivateSupport.dylib")
        if frameworkSupport {
            try await compilePreviewLibrary(at: privateSupport, value: 7, platform: .macOS, installName: privateSupport.path)
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", privateSupport.path])
        }
        for name in ["Source", "Support"] {
            let framework = frameworkSupport && name == "Support"
            let dynamic = framework && kind != .staticFrameworkDependency
            let source = root.appendingPathComponent(name + ".swift")
            let object = root.appendingPathComponent(name + "-part.o")
            let output = nativeProducts.appendingPathComponent(framework
                ? "PackageFrameworks/Support.framework/Versions/A/Support" : name + ".o")
            let body = name == "Source"
                ? "@_silgen_name(\"support_value\") func supportValue() -> Int32\n@_cdecl(\"source_value\") public func value() -> Int32 { supportValue() + 3 }"
                : framework
                    ? "@_silgen_name(\"preview_fixture_value\") func privateValue() -> Int32\n@_cdecl(\"support_value\") public func value() -> Int32 { privateValue() }"
                    : "@_cdecl(\"support_value\") public func value() -> Int32 { 7 }"
            try Data("""
            import Foundation
            @objc(Hostless\(name)Token) public final class Token: NSObject {
                @objc public static func moduleBundle() -> Bundle { .module }
            }
            extension Bundle {
                static let module: Bundle = {
                    let override = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"].map { URL(fileURLWithPath: $0) }
                    let candidates = [override, Bundle.main.resourceURL, Bundle(for: Token.self).resourceURL, Bundle.main.bundleURL]
                    for candidate in candidates {
                        if let candidate, let bundle = Bundle(url: candidate.appendingPathComponent("\(name)Resources.bundle")) {
                            return bundle
                        }
                    }
                    fatalError("Missing \(name)Resources.bundle")
                }()
            }
            \(body)
            """.utf8).write(to: source)
            let compile = ["swiftc", "-parse-as-library", "-c", "-module-name", name, "-target",
                NativePreviewPlatform.macOS.triple, source.path, "-o", object.path]
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + compile)
            let fileList = root.appendingPathComponent(name + ".LinkFileList")
            try (object.path + "\n").write(to: fileList, atomically: true, encoding: .utf8)
            let link: [String]
            if framework {
                let resources = output.deletingLastPathComponent().appendingPathComponent("Resources")
                try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.DynamicSupport",
                    "CFBundleExecutable": "Support", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
                    .write(to: resources.appendingPathComponent("Info.plist"))
                let framework = output.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
                try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Support").path, withDestinationPath: "Versions/Current/Support")
                try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
                link = dynamic
                    ? ["swiftc", "-emit-library", "-target", NativePreviewPlatform.macOS.triple, object.path, privateSupport.path,
                        "-Xlinker", "-install_name", "-Xlinker", "@rpath/Support.framework/Versions/A/Support", "-o", output.path]
                    : ["libtool", "-static", "-filelist", fileList.path, "-o", output.path]
            } else {
                link = ["clang", "-r", "-nostdlib", "-target", NativePreviewPlatform.macOS.triple,
                    "-filelist", fileList.path, "-o", output.path]
            }
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + link)
            var target = NativePreviewBuild.Target(moduleName: name, buildableName: name, sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: link, linkerWorkingDirectory: root.path,
                objects: [(object, [source])], debugDylibEnabled: false, isRunnable: false,
                compilerCommand: .init(arguments: compile, workingDirectory: root), isDynamicPackageProduct: dynamic)
            try await target.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            targets.append(target)
            let resource = nativeProducts.appendingPathComponent(name + "Resources.bundle")
            let resources = resource.appendingPathComponent("Contents/Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap." + name + ".resources",
                "CFBundlePackageType": "BNDL"], format: .binary, options: 0).write(to: resource.appendingPathComponent("Contents/Info.plist"))
            try Data((name + " resource").utf8).write(to: resources.appendingPathComponent("Marker.txt"))
            resourceURLs.append(resource)
        }
        if frameworkSupport {
            let source = NSObject(), support = NSObject(), library = NSObject()
            let dependencies = [ObjectIdentifier(source): [support], ObjectIdentifier(support): [library]]
            let privateTarget = NativePreviewBuild.Target(moduleName: nil, buildableName: "PrivateSupport", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: ["clang", "-dynamiclib", "-o", privateSupport.path],
                linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
            if kind == .staticFrameworkDependency { targets[1].dependencies = [privateTarget] }
            let inputs = try NativePreviewBuild.linkDependencies(for: source, dependencies: dependencies,
                jitBuildables: [ObjectIdentifier(support)], targets: [ObjectIdentifier(support): targets[1], ObjectIdentifier(library): privateTarget],
                forSnippet: true)
            #expect(inputs.compactMap(\.outputURL).contains(privateSupport) == (kind == .staticFrameworkDependency))
        }
        targets[0].dependencies = [targets[1]]
        targets[0].resourceURLs = resourceURLs
        var roots = kind == .dynamicDependency || kind == .staticFrameworkDependency ? targets : [targets[0]]
        if kind == .dynamicSource {
            let output = nativeProducts.appendingPathComponent("PackageFrameworks/Source.framework/Source")
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            let sourceObject = try #require(targets[0].outputURL)
            let support = try #require(targets[1].outputURL)
            let link = ["swiftc", "-emit-library", "-target", NativePreviewPlatform.macOS.triple,
                sourceObject.path, support.path, "-Xlinker", "-install_name", "-Xlinker", "@rpath/Source.framework/Source", "-o", output.path]
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx"] + link)
            var sourceProduct = NativePreviewBuild.Target(moduleName: "Source", buildableName: "Source.framework", sdkRoot: "macosx",
                sdkVariant: nil, architecture: "arm64", linkCommandLine: link, linkerWorkingDirectory: root.path,
                objects: [(sourceObject, [])], debugDylibEnabled: false, isRunnable: false,
                isDynamicPackageProduct: true, dependencies: targets, resourceURLs: resourceURLs)
            try await sourceProduct.resolveLinkCommand(swiftOptions: { try SwiftLinkOptions.read(from: installation) }) { nil }
            roots = [sourceProduct]
            targets.append(sourceProduct)
        }
        roots[0].containsPreviewSource = true
        let source = root.appendingPathComponent("Source.swift")
        let selection = try NativePreviewStaging.selectTarget(targets, source: source, platform: .macOS)
        #expect(selection.source.outputURL == selection.host.outputURL)
        let originalFiles = try targets.map { try #require($0.outputURL) } + (frameworkSupport ? [privateSupport] : [])
        let original = try originalFiles.map { try Data(contentsOf: $0) }
        let helper = root.appendingPathComponent("Helper")
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loader = root.appendingPathComponent("Loader.m")
        try Data("""
        #import <Foundation/Foundation.h>
        #import <objc/runtime.h>
        #include <dlfcn.h>
        #include <stdio.h>
        @interface NSObject (ModuleProbe)
        + (NSBundle *)moduleBundle;
        @end
        int main(int argc, char **argv) {
            @autoreleasepool {
                for (int i = 1; i < argc; i++) {
                    if (!dlopen(argv[i], RTLD_NOW | RTLD_GLOBAL)) { fputs(dlerror(), stderr); return 1; }
                }
                int (*value)(void) = dlsym(RTLD_DEFAULT, "source_value");
                if (!value) { fputs(dlerror(), stderr); return 1; }
                NSMutableDictionary *result = [@{@"value": @(value()), @"main": NSBundle.mainBundle.bundleIdentifier,
                    @"mainName": NSBundle.mainBundle.bundleURL.lastPathComponent} mutableCopy];
                for (NSString *name in @[@"Source", @"Support"]) {
                    Class token = NSClassFromString([NSString stringWithFormat:@"Hostless%@Token", name]);
                    if (!token) return 2;
                    NSBundle *owner = [NSBundle bundleForClass:token];
                    NSBundle *module = [(id)token moduleBundle];
                    NSString *marker = [NSString stringWithContentsOfURL:[module URLForResource:@"Marker" withExtension:@"txt"]
                        encoding:NSUTF8StringEncoding error:nil];
                    result[name] = @{@"owner": owner.bundleURL.path, @"identifier": owner.bundleIdentifier ?: NSNull.null,
                        @"module": module.bundleIdentifier ?: NSNull.null, @"marker": marker ?: NSNull.null,
                        @"image": @(class_getImageName(token))};
                }
                NSData *data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
                fwrite(data.bytes, 1, data.length, stdout);
                return 0;
            }
        }
        """.utf8).write(to: loader)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", "-fobjc-arc",
            "-framework", "Foundation", loader.path, "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])
        let agent = try previewAgent(in: root, helper: helper)
        let app = root.appendingPathComponent("Staged").appendingPathComponent(agent.lastPathComponent)
        try FileManager.default.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: false)
        let products = try NativePreviewStaging.prepareApp(product: agent, sourceProduct: selection.source.outputURL,
            helper: helper, app: app, platform: .macOS, staticProduct: true, resourceURLs: selection.source.resourceURLs)
        let process = NativePreviewProcess(installation: installation, artifacts: root)
        let images = try await NativePreviewStaging.linkStaticProducts(for: roots, in: app, products: products,
            platform: .macOS, process: process)
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: roots, targets: targets, platform: .macOS,
            in: products, agentApp: app, linkedImages: images)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: products)
        let libraries = dependencies.rootLibraries.map { products.appendingPathComponent($0) }
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies, in: products, process: process)
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        let executable = NativePreviewPlatform.macOS.executableDirectory(in: app).appendingPathComponent("XcodeMCPPreviewRenderer")
        let text = try await process.run(executable.path, libraries.map(\.path), environment: ["PACKAGE_RESOURCE_BUNDLE_PATH": products.path])
        let result = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(result["value"] as? Int == 10)
        #expect(result["main"] as? String == Bundle(url: agent)?.bundleIdentifier)
        #expect(result["mainName"] as? String == agent.lastPathComponent)
        for name in ["Source", "Support"] {
            let record = try #require(result[name] as? [String: Any])
            let agentOwned = (kind == .dynamicSource && name == "Source") || (kind == .dynamicDependency && name == "Support")
            let loadedImage = URL(filePath: try #require(record["image"] as? String)).resolvingSymlinksInPath()
            if agentOwned {
                #expect(record["owner"] as? String == app.resolvingSymlinksInPath().path)
                #expect(record["identifier"] as? String == Bundle(url: agent)?.bundleIdentifier)
                #expect(loadedImage.deletingLastPathComponent() == executable.deletingLastPathComponent().resolvingSymlinksInPath())
                #expect(libraries.map { $0.resolvingSymlinksInPath() }.contains(loadedImage))
            } else if kind == .dynamicSource {
                #expect(record["identifier"] as? String == "dev.lynnswap.DynamicSupport")
                #expect(URL(filePath: try #require(record["owner"] as? String)).lastPathComponent == "Support.framework")
            } else {
                #expect(record["owner"] as? String == products.resolvingSymlinksInPath().path)
                #expect(record["identifier"] is NSNull)
                let owner = kind == .staticFrameworkDependency && name == "Support" ? targets[1] : selection.source
                let ownerOutput = try #require(owner.outputURL).resolvingSymlinksInPath()
                #expect(loadedImage == images[ownerOutput]?.url.resolvingSymlinksInPath())
            }
            #expect(record["module"] as? String == "dev.lynnswap." + name + ".resources")
            #expect(record["marker"] as? String == name + " resource")
        }
        let sourceRecord = try #require(result["Source"] as? [String: Any])
        let sourceImage = URL(filePath: try #require(sourceRecord["image"] as? String)).resolvingSymlinksInPath()
        #expect(try NativePreviewBinary.dynamicLibrary(at: sourceImage)?.dependencies.contains(where: { $0.contains(privateSupport.lastPathComponent) }) == false)
        if kind == .staticFrameworkDependency {
            let supportRecord = try #require(result["Support"] as? [String: Any])
            let supportImage = URL(filePath: try #require(supportRecord["image"] as? String)).resolvingSymlinksInPath()
            #expect(sourceImage != supportImage)
            #expect(libraries.map { $0.resolvingSymlinksInPath() } == [sourceImage, supportImage])
            let sourceSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-jU", sourceImage.path]).split(whereSeparator: \.isNewline)
            let supportSymbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-jU", supportImage.path]).split(whereSeparator: \.isNewline)
            #expect(sourceSymbols.contains("_source_value"))
            #expect(!sourceSymbols.contains("_support_value"))
            #expect(supportSymbols.contains("_support_value"))
            #expect(!supportSymbols.contains("_source_value"))
            #expect(try NativePreviewBinary.dynamicLibrary(at: sourceImage)?.dependencies.contains(where: { $0.contains(supportImage.lastPathComponent) }) == true)
            #expect(try NativePreviewBinary.dynamicLibrary(at: supportImage)?.dependencies.contains(where: { $0.contains(privateSupport.lastPathComponent) }) == true)
        }
        #expect(try originalFiles.map { try Data(contentsOf: $0) } == original)
    }

    @Test func catalystStaticFrameworkUsesItsSDKFrameworks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let platform = NativePreviewPlatform.catalyst
        let framework = root.appendingPathComponent("FixtureKit.framework")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        let binary = framework.appendingPathComponent("FixtureKit")
        let code = root.appendingPathComponent("FixtureRepresentable.swift")
        let object = root.appendingPathComponent("FixtureRepresentable.o")
        try Data("""
        import SwiftUI
        import UIKit
        public struct FixtureRepresentable: UIViewRepresentable {
            public init() {}
            public func makeUIView(context: Context) -> UIView { UIView() }
            public func updateUIView(_ view: UIView, context: Context) {}
        }
        """.utf8).write(to: code)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk, "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let support = URL(filePath: sdk).appendingPathComponent("System/iOSSupport")
        let compileCommand = ["swiftc", "-parse-as-library", "-c", "-target", platform.triple, "-sdk", sdk,
            "-Fsystem", support.appendingPathComponent("System/Library/Frameworks").path,
            "-I", support.appendingPathComponent("usr/include").path, code.path, "-o", object.path]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", platform.sdk] + compileCommand)
        let command = ["libtool", "-static", "-L" + root.path, object.path, "-o", binary.path]
        try await previewBinaryOutput("/usr/bin/xcrun", command)
        let target = NativePreviewBuild.Target(moduleName: "FixtureKit", buildableName: "FixtureKit.framework",
            sdkRoot: sdk, sdkVariant: "iosmac", architecture: "arm64", linkCommandLine: command,
            linkerWorkingDirectory: root.path, objects: [(object, [code])], debugDylibEnabled: false, isRunnable: false,
            compilerCommand: .init(arguments: compileCommand, workingDirectory: root))
        let original = try Data(contentsOf: binary)
        let products = root.appendingPathComponent("Staged/Products/Debug")
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: framework, to: products.appendingPathComponent(framework.lastPathComponent))
        let developer = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developer)), artifacts: root)
        let image = try await NativePreviewStaging.linkStaticProduct(target, in: root.appendingPathComponent("Staged/Preview.app"),
            products: products, platform: platform, process: process).url
        let linked = try #require(try NativePreviewBinary.dynamicLibrary(at: image))
        #expect(linked.dependencies.contains { $0.contains("/iOSSupport/") && $0.contains("/SwiftUI.framework/") })
        let symbols = try await previewBinaryOutput("/usr/bin/xcrun", ["nm", "-j", image.path])
        #expect(symbols.contains("FixtureRepresentable"))
        #expect(try Data(contentsOf: binary) == original)
    }

    @Test(arguments: [NativePreviewPlatform.iOS, .macOS])
    func stagedFrameworkRetainsItsOwnBundleAndResources(platform: NativePreviewPlatform) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("FixtureKit.framework")
        let resources = platform == .macOS ? framework.appendingPathComponent("Versions/A/Resources") : framework
        let relativeBinary = platform == .macOS ? "Versions/A/FixtureKit" : "FixtureKit"
        let binary = framework.appendingPathComponent(relativeBinary)
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        try await compilePreviewLibrary(at: binary, platform: platform)
        if platform == .macOS {
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path, withDestinationPath: "Versions/Current/Resources")
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("FixtureKit").path, withDestinationPath: "Versions/Current/FixtureKit")
        }
        let identifier = "dev.lynnswap.FixtureKit"
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "FixtureKit", "CFBundleName": "FixtureKit",
                    "CFBundleDisplayName": "Framework", "CFBundlePackageType": "FMWK"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        try Data("framework resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        let localization = resources.appendingPathComponent("ja.lproj")
        try FileManager.default.createDirectory(at: localization, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleDisplayName": "Framework JA"], format: .xml, options: 0)
            .write(to: localization.appendingPathComponent("InfoPlist.strings"))
        try Data("renderer".utf8).write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))

        let agent = try previewAgent(in: root, helper: helper, platform: platform)
        try NativePreviewStaging.prepareApp(product: agent, sourceProduct: framework, helper: helper, app: app, platform: platform)

        let staged = platform.frameworksDirectory(in: app).appendingPathComponent("FixtureKit.framework")
        let bundle = try #require(Bundle(url: staged))
        #expect(bundle.bundleIdentifier == identifier)
        let marker = try #require(bundle.url(forResource: "Marker", withExtension: "txt"))
        #expect(try String(contentsOf: marker, encoding: .utf8) == "framework resource")
        #expect(Bundle(url: app)?.bundleIdentifier == Bundle(url: agent)?.bundleIdentifier)
        let expectedFamilies: [Int]? = platform == .iOS ? [1, 2] : nil
        #expect(Bundle(url: app)?.infoDictionary?["UIDeviceFamily"] as? [Int] == expectedFamilies)
        #expect(Bundle(url: app)?.url(forResource: "Marker", withExtension: "txt") == nil)
        #expect(try NativePreviewStaging.appName(product: framework, containingApp: nil, localization: "ja-JP") == "Framework JA")
        #expect(try Data(contentsOf: platform.executableDirectory(in: app).appendingPathComponent("XcodeMCPPreviewRenderer")) == Data("renderer".utf8))
        let libraries = try NativePreviewStaging.registryLibraries(in: app, previewLibraries: [])
        let paths = try NativePreviewStaging.libraryPaths(in: app, previewLibraries: [], registryLibraries: libraries, sourceOutput: binary)
        #expect(paths == [String(staged.appendingPathComponent(relativeBinary).path.dropFirst(app.path.count + 1))])
        #expect(try String(contentsOf: resources.appendingPathComponent("Marker.txt"), encoding: .utf8) == "framework resource")
    }

    enum FrameworkDependencyKind: CaseIterable {
        case built, prebuilt, absoluteBuilt
    }

    @Test(arguments: FrameworkDependencyKind.allCases)
    func standaloneFrameworkStagesItsTransitiveDependencies(kind: FrameworkDependencyKind) async throws {
        let prebuilt = kind == .prebuilt
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = NativePreviewSession(directory: root, artifactsRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let products = root.appendingPathComponent("Products")
        let source = products.appendingPathComponent("Feature.framework/Feature")
        let dependencyAlias = products.appendingPathComponent("Dependency.framework/Dependency")
        let dependency = prebuilt ? products.appendingPathComponent("Dependency.framework/Versions/A/Dependency") : dependencyAlias
        let otherDependency = root.appendingPathComponent("OtherProducts/Dependency.framework/Dependency")
        let library = (prebuilt ? products : root).appendingPathComponent("Support/libSupport.dylib")
        let absoluteSupport = products.appendingPathComponent("Vendor/libSupport.dylib")
        let leaf = products.appendingPathComponent("Vendor/libLeaf.dylib")
        let unrelated = products.appendingPathComponent("libUnrelated.dylib")
        for binary in [source, dependency, otherDependency] {
            let resources = binary.deletingLastPathComponent().appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": "dev.lynnswap." + binary.lastPathComponent,
                        "CFBundleExecutable": binary.lastPathComponent, "CFBundlePackageType": "FMWK"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                .write(to: resources.appendingPathComponent("Info.plist"))
        }
        if prebuilt {
            let framework = dependencyAlias.deletingLastPathComponent()
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path,
                withDestinationPath: "A")
            try FileManager.default.createSymbolicLink(atPath: dependencyAlias.path, withDestinationPath: "Versions/Current/Dependency")
            try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Resources").path,
                withDestinationPath: "Versions/Current/Resources")
        }
        let marker = dependency.deletingLastPathComponent().appendingPathComponent("Resources/Marker.txt")
        try Data("dependency resource".utf8).write(to: marker)
        try Data("unrelated dependency resource".utf8)
            .write(to: otherDependency.deletingLastPathComponent().appendingPathComponent("Resources/Marker.txt"))
        let installed = root.appendingPathComponent("Install/libSupport.dylib")
        let libraryIdentifier = prebuilt ? "@loader_path/../../../Support/libSupport.dylib" : installed.path
        if prebuilt {
            try await compilePreviewLibrary(at: leaf, platform: .macOS, installName: "@rpath/libLeaf.dylib")
            try await compilePreviewLibrary(at: absoluteSupport, platform: .macOS, installName: absoluteSupport.path, libraries: [leaf])
        } else if kind == .absoluteBuilt {
            try await compilePreviewLibrary(at: installed, value: 13, platform: .macOS, installName: libraryIdentifier)
        }
        try await compilePreviewLibrary(at: library, platform: .macOS, installName: libraryIdentifier,
            libraries: prebuilt ? [absoluteSupport] : [])
        try await compilePreviewLibrary(at: unrelated, platform: .macOS, installName: "@rpath/libUnrelated.dylib")
        let sourceCode = root.appendingPathComponent("Feature.c")
        try Data("int dependency_value(void) { return 13; }\n".utf8).write(to: sourceCode)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-dynamiclib", "-target",
            NativePreviewPlatform.macOS.triple, sourceCode.path, "-install_name", "@rpath/Dependency.framework/Dependency",
            "-o", otherDependency.path])
        try Data("int dependency_value(void) { return 0; }\n".utf8).write(to: sourceCode)
        let sdk = try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sdkAlias = root.appendingPathComponent("MacOSX.sdk")
        try FileManager.default.createSymbolicLink(at: sdkAlias, withDestinationURL: URL(filePath: sdk))
        let unexportedSymbols = root.appendingPathComponent("FrameworkDependencyUnexportedSymbols.txt")
        try Data().write(to: unexportedSymbols)
        var dependencyInputs = [sourceCode.path]
        let list = root.appendingPathComponent("Dependency.LinkFileList")
        if kind == .built {
            let object = root.appendingPathComponent("Dependency.o")
            try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-target", NativePreviewPlatform.macOS.triple,
                "-c", sourceCode.path, "-o", object.path])
            try Data("\(object.path)\n".utf8).write(to: list)
            dependencyInputs = ["-filelist", list.path, "-Xlinker", "-dependency_info", "-Xlinker", root.appendingPathComponent("Dependency.dat").path]
        }
        let dependencyLinkArguments = ["-dynamiclib", "-target", NativePreviewPlatform.macOS.triple] + dependencyInputs
            + ["-install_name", "@rpath/Dependency.framework/Dependency", "-o", dependency.path,
               "-L", library.deletingLastPathComponent().path, "-lSupport", "-Wl,-no_adhoc_codesign"]
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang"] + dependencyLinkArguments)
        if kind == .built { try FileManager.default.removeItem(at: list) }
        // The indirect Support library provides preview_fixture_value at runtime.
        try Data("""
        extern int preview_fixture_value(void), dependency_value(void);
        int feature_value(void) { return dependency_value() + preview_fixture_value(); }
        """.utf8).write(to: sourceCode)
        let lookup = prebuilt ? ["-Wl,-U,_preview_fixture_value"] : ["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"]
        // The two frameworks share an install name. The run path selects
        // the implementation and resources, even when -F selected the other.
        let linkDirectory = kind == .built ? root.appendingPathComponent("OtherProducts") : products
        // Reserve room for changing the staged copy's dependency references.
        let sourceLinkArguments = ["-dynamiclib", "-target", NativePreviewPlatform.macOS.triple,
            sourceCode.path, "-isysroot", sdkAlias.path, "-install_name", "@rpath/Feature.framework/Feature", "-o", source.path,
            "-Wl,-headerpad_max_install_names", "-Wl,-no_adhoc_codesign"]
            + lookup
            + ["-Xlinker", "-unexported_symbols_list", "-Xlinker", unexportedSymbols.path]
            + (prebuilt ? ["-Wl,-rpath,@loader_path/..", "-Wl,-rpath,@loader_path/../Vendor", dependencyAlias.path]
                : ["-F", linkDirectory.path, "-framework", "Dependency"])
            + (kind == .built ? ["-Wl,-rpath," + products.path] : [])
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang"] + sourceLinkArguments)
        let runtimeBinaries = [source, dependency, kind == .absoluteBuilt ? installed : library] + (prebuilt ? [absoluteSupport, leaf] : [])
        let originalBinaries = runtimeBinaries + (kind == .absoluteBuilt ? [library] : [])
        for binary in originalBinaries + [otherDependency] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", binary.path])
        }
        let original = try originalBinaries.map { try Data(contentsOf: $0) }
        func target(_ binary: URL, command: [String]? = nil) -> NativePreviewBuild.Target {
            NativePreviewBuild.Target(moduleName: binary.lastPathComponent, buildableName: binary.lastPathComponent,
                sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: command ?? ["-o", binary.path],
                linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
        }
        let sourceTarget = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "Feature.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: sourceLinkArguments,
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
        var targets = prebuilt ? [sourceTarget] : [sourceTarget, target(otherDependency),
            target(dependency, command: dependencyLinkArguments), target(unrelated)]
        if kind == .absoluteBuilt { targets.append(target(library)) }
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [sourceTarget], targets: targets, platform: .macOS,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), sourceProduct: source.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loaderSource = root.appendingPathComponent("Loader.c")
        try Data("#include <dlfcn.h>\n#include <stdio.h>\nint main(int argc, char **argv) { if (dlopen(argv[1], RTLD_NOW)) return 0; fputs(dlerror(), stderr); return 1; }\n".utf8)
            .write(to: loaderSource)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", loaderSource.path,
            "-Wl,-rpath,@executable_path/../Frameworks", "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])
        if prebuilt {
            try await previewBinaryOutput(helper.appendingPathComponent("XcodeMCPPreviewRenderer").path, [source.path])
        }
        let agent = try previewAgent(in: root, helper: helper)
        try NativePreviewStaging.prepareApp(product: agent, sourceProduct: source.deletingLastPathComponent(), helper: helper, app: app,
            platform: .macOS)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: NativePreviewPlatform.macOS.frameworksDirectory(in: app))
        let developerDirectory = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developerDirectory)), artifacts: root)
        let frameworks = app.appendingPathComponent("Contents/Frameworks")
        let stagedLibraries = try NativePreviewStaging.registryLibraries(in: app, previewLibraries: [])
        for binary in runtimeBinaries {
            #expect(try stagedLibraries.contains { try NativePreviewBinary.matches(binary, $0) })
        }
        #expect(try !stagedLibraries.contains { try NativePreviewBinary.matches(unrelated, $0) })
        let paths = try NativePreviewStaging.libraryPaths(in: app, previewLibraries: [],
            registryLibraries: stagedLibraries, sourceOutput: source)
        #expect(paths == ["Contents/Frameworks/Feature.framework/Feature"])
        let dependencyPath = try #require(dependencies.products[dependencyAlias.deletingLastPathComponent().resolvingSymlinksInPath()])
        let stagedDependency = try #require(Bundle(url: frameworks.appendingPathComponent(dependencyPath)))
        let stagedMarker = try #require(stagedDependency.url(forResource: "Marker", withExtension: "txt"))
        #expect(try String(contentsOf: stagedMarker, encoding: .utf8) == "dependency resource")
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), process: process)
        try await previewBinaryOutput(app.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer").path,
            [frameworks.appendingPathComponent("Feature.framework/Feature").path])
        let swift = root.appendingPathComponent("Value.swift")
        let object = root.appendingPathComponent("Value.o")
        try Data(#"@_silgen_name("feature_value") func value() -> Int32"#.utf8).write(to: swift)
        let frontend = try await previewBinaryOutput("/usr/bin/xcrun", ["--find", "swift-frontend"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let compilerTarget = kind == .absoluteBuilt ? "arm64-apple-macos10.14" : NativePreviewPlatform.macOS.triple
        let snippetTarget = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "Feature.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["clang"] + sourceLinkArguments + [object.path] + (kind == .absoluteBuilt ? [library.path] : []),
            linkerWorkingDirectory: root.path, objects: [(object, [swift])], debugDylibEnabled: false, isRunnable: false,
            compilerCommand: .init(arguments: [frontend, "-frontend", "-c", "-target", compilerTarget, "-sdk", sdk,
                "-parse-as-library", "-module-name", "Feature", "-primary-file", swift.path, "-o", object.path], workingDirectory: root))
        let snippet = NativeCodeSnippet(workspaceIdentifier: "workspace", sourceFilePath: swift.lastPathComponent,
            codeSnippet: "print(value())", purpose: "Load the framework's dependencies", timeout: nil)
        let output = try await NativePreviewTool.withStagedDirectory(in: root) { directory in
            let program = try await snippet.build(source: swift,
                selection: .init(source: snippetTarget, host: snippetTarget, dependencyTargets: targets),
                platform: .macOS, directory: directory, session: session, process: process)
            return try await process.run(program.executable.path, [], directory: directory)
        }
        #expect(output == (kind == .absoluteBuilt ? "13\n" : "0\n"))
        #expect(try originalBinaries.map { try Data(contentsOf: $0) } == original)
    }

    @Test func standaloneFrameworkTraversesInnerLibrariesWithoutCopyingItsBundleAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let framework = root.appendingPathComponent("Feature.framework")
        let source = framework.appendingPathComponent("Feature")
        let inner = framework.appendingPathComponent("Libraries/libInner.dylib")
        let support = root.appendingPathComponent("Support/libSupport.dylib")
        let resources = framework.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "dev.lynnswap.Feature",
            "CFBundleExecutable": "Feature", "CFBundlePackageType": "FMWK"], format: .binary, options: 0)
            .write(to: resources.appendingPathComponent("Info.plist"))
        try Data("framework resource".utf8).write(to: resources.appendingPathComponent("Marker.txt"))
        try await compilePreviewLibrary(at: support, platform: .macOS, installName: "@loader_path/../../Support/libSupport.dylib")
        try await compilePreviewLibrary(at: inner, platform: .macOS, installName: "@loader_path/Libraries/libInner.dylib", libraries: [support])
        try await compilePreviewLibrary(at: source, platform: .macOS, libraries: [inner])
        for binary in [source, inner, support] {
            try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", binary.path])
        }
        try await previewBinaryOutput("/usr/bin/codesign", ["--force", "--sign", "-", framework.path])
        let original = try [source, inner, support].map { try Data(contentsOf: $0) }
        let target = NativePreviewBuild.Target(moduleName: "Feature", buildableName: "Feature.framework",
            sdkRoot: "macosx", sdkVariant: nil, architecture: "arm64", linkCommandLine: ["-o", source.path],
            linkerWorkingDirectory: root.path, objects: [], debugDylibEnabled: false, isRunnable: false)
        let helper = root.appendingPathComponent("Helper")
        let app = root.appendingPathComponent("Preview.app")
        let dependencies = try NativePreviewStaging.frameworkDependencies(for: [target], targets: [target], platform: .macOS,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), sourceProduct: framework)
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        let loaderSource = root.appendingPathComponent("Loader.c")
        try Data("#include <dlfcn.h>\n#include <stdio.h>\nint main(int argc, char **argv) { if (dlopen(argv[1], RTLD_NOW)) return 0; fputs(dlerror(), stderr); return 1; }\n".utf8)
            .write(to: loaderSource)
        try await previewBinaryOutput("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "-arch", "arm64", loaderSource.path,
            "-Wl,-rpath,@executable_path/../Frameworks",
            "-o", helper.appendingPathComponent("XcodeMCPPreviewRenderer").path])

        try await previewBinaryOutput(helper.appendingPathComponent("XcodeMCPPreviewRenderer").path, [source.path])

        let agent = try previewAgent(in: root, helper: helper)
        try NativePreviewStaging.prepareApp(product: agent, sourceProduct: framework, helper: helper, app: app, platform: .macOS)
        try NativePreviewStaging.copyFrameworkDependencies(dependencies, into: NativePreviewPlatform.macOS.frameworksDirectory(in: app))

        let developerDirectory = try await previewBinaryOutput("/usr/bin/xcode-select", ["-p"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let process = NativePreviewProcess(installation: try NativeXcodeInstallation(developerDirectory: URL(filePath: developerDirectory)), artifacts: root)
        try await NativePreviewStaging.relocateFrameworkDependencies(dependencies,
            in: NativePreviewPlatform.macOS.frameworksDirectory(in: app), process: process)

        try await previewBinaryOutput(app.appendingPathComponent("Contents/MacOS/XcodeMCPPreviewRenderer").path,
            [app.appendingPathComponent("Contents/Frameworks/Feature.framework/Feature").path])
        #expect(try [source, inner, support].map { try Data(contentsOf: $0) } == original)
        #expect(try String(contentsOf: app.appendingPathComponent("Contents/Frameworks/Feature.framework/Resources/Marker.txt"),
            encoding: .utf8) == "framework resource")
        try await previewBinaryOutput("/usr/bin/codesign", ["--verify", "--strict", app.appendingPathComponent("Contents/Frameworks/Feature.framework").path])
    }

    @Test(arguments: [false, true])
    func extensionPreviewsUseTheirOwnBundle(linkedLibrary: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("ExtensionView.swift")
        let library = root.appendingPathComponent("ExtensionPreview.o")
        let extensionPath = linkedLibrary ? "Host.app/PlugIns/Extension.appex" : "Extension.appex"
        let target = NativePreviewBuild.Target(moduleName: "Extension", buildableName: "Extension.appex",
            sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", root.appendingPathComponent("\(extensionPath)/Extension.debug.dylib").path]
                + (linkedLibrary ? [library.path] : []),
            linkerWorkingDirectory: nil, objects: linkedLibrary ? [] : [(source.appendingPathExtension("o"), Set([source]))],
            debugDylibEnabled: true, isRunnable: true)
        let targets = [target] + (linkedLibrary ? [NativePreviewBuild.Target(moduleName: "ExtensionPreview",
            buildableName: "ExtensionPreview.o", sdkRoot: "iphonesimulator", sdkVariant: nil, architecture: "arm64",
            linkCommandLine: ["-o", library.path], linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
            debugDylibEnabled: false, isRunnable: false)] : [])

        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.host.outputURL == target.outputURL)
        #expect(selected.source.moduleName == (linkedLibrary ? "ExtensionPreview" : "Extension"))
    }

    @Test func sharedAppAndExtensionSourceUsesRunnable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("SharedView.swift")
        let targets = ["Extension.appex", "Host.app"].map { product in
            NativePreviewBuild.Target(moduleName: product, buildableName: product, sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(product)/Preview.debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [(source.appendingPathExtension("o"), [source])],
                debugDylibEnabled: true, isRunnable: product == "Host.app")
        }
        let selected = try NativePreviewStaging.selectTarget(targets, source: source, platform: .iOS)
        #expect(selected.host.outputURL == targets[1].outputURL)
        #expect(selected.source.outputURL == targets[1].outputURL)
    }

    @Test func extensionContainingAppMustEmbedTheSourceBinary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("Extension.appex/Extension.debug.dylib")
        try await compilePreviewLibrary(at: output)
        let wrong = root.appendingPathComponent("Wrong.app/PlugIns/Extension.appex/Extension.debug.dylib")
        let matching = root.appendingPathComponent("Matching.app/PlugIns/Extension.appex/Extension.debug.dylib")
        let unselected = root.appendingPathComponent("Unselected.app/PlugIns/Extension.appex/Extension.debug.dylib")
        try await compilePreviewLibrary(at: wrong, value: 1)
        for embedded in [matching, unselected] {
            try FileManager.default.createDirectory(at: embedded.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: output, to: embedded)
        }
        let hosts = ["Wrong", "Unselected", "Matching"].map { name in
            NativePreviewBuild.Target(moduleName: name, buildableName: "\(name).app", sdkRoot: "iphonesimulator",
                sdkVariant: nil, architecture: "arm64",
                linkCommandLine: ["-o", root.appendingPathComponent("\(name).app/\(name).debug.dylib").path],
                linkerWorkingDirectory: nil, objects: [],
                debugDylibEnabled: true, isRunnable: name != "Unselected")
        }
        #expect(try NativePreviewStaging.containingApp(for: output, targets: hosts)?.path
            == root.appendingPathComponent("Matching.app").path)
        #expect(try NativePreviewStaging.containingApp(for: output, targets: [hosts[0]]) == nil)
    }

    @Test(arguments: [false, true])
    func preparingExtensionPreservesItsResourcesAndSharedFrameworks(nativeClient: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let containing = root.appendingPathComponent("Host.app", isDirectory: true)
        let product = containing.appendingPathComponent("PlugIns/Extension.appex", isDirectory: true)
        let helper = root.appendingPathComponent("Helper", isDirectory: true)
        let app = root.appendingPathComponent("Preview.app", isDirectory: true)
        for directory in [product.appendingPathComponent("Frameworks"), containing.appendingPathComponent("Frameworks"),
                          helper.appendingPathComponent("Frameworks")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = Data("extension resource".utf8)
        let localFramework = Data("extension framework".utf8)
        let sharedFramework = Data("shared framework".utf8)
        try resource.write(to: product.appendingPathComponent("Assets.car"))
        try localFramework.write(to: product.appendingPathComponent("Frameworks/libLocal.dylib"))
        try sharedFramework.write(to: containing.appendingPathComponent("Frameworks/libLocal.dylib"))
        try sharedFramework.write(to: containing.appendingPathComponent("Frameworks/libShared.dylib"))
        try Data("renderer".utf8).write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))
        let info: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.Host.Extension", "CFBundleExecutable": "Extension",
            "CFBundlePackageType": "XPC!", "MinimumOSVersion": "27.0", "UIDeviceFamily": [1],
            "NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]]
        let originalInfo = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try originalInfo.write(to: product.appendingPathComponent("Info.plist"))

        let clientIdentifier = nativeClient ? "dev.lynnswap.PreviewClient" : nil
        try NativePreviewStaging.prepareApp(product: product, helper: helper, app: app, containingApp: containing,
            clientIdentifier: clientIdentifier)

        #expect(try Data(contentsOf: app.appendingPathComponent("Assets.car")) == resource)
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/libLocal.dylib")) == localFramework)
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/libShared.dylib")) == sharedFramework)
        let rawInfo = try unsafe PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil)
        let stagedInfo = try #require(rawInfo as? [String: Any])
        #expect(stagedInfo["CFBundleIdentifier"] as? String == (clientIdentifier ?? "dev.lynnswap.Host.Extension"))
        #expect(stagedInfo["CFBundlePackageType"] as? String == "APPL")
        #expect(stagedInfo["UIDeviceFamily"] as? [Int] == [1])
        #expect(stagedInfo["NSExtension"] == nil)
        #expect(try Data(contentsOf: product.appendingPathComponent("Frameworks/libLocal.dylib")) == localFramework)
        #expect(try Data(contentsOf: containing.appendingPathComponent("Frameworks/libLocal.dylib")) == sharedFramework)
        #expect(try Data(contentsOf: product.appendingPathComponent("Info.plist")) == originalInfo)
    }

    @Test(arguments: [true, false])
    func activityNameUsesLocalizedContainingAppWithExtensionFallback(hasContainingApp: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let parent = root.appendingPathComponent("Host.app", isDirectory: true)
        let product = parent.appendingPathComponent("PlugIns/Widget.appex", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (bundle, identifier, info, localized) in [
            (parent, "dev.lynnswap.Host", ["CFBundleName": "Parent fallback", "CFBundleDisplayName": "Parent"],
             ["CFBundleDisplayName": "Parent JA"]),
            (product, "dev.lynnswap.Host.Widget", ["CFBundleName": "Extension"], ["CFBundleName": "Extension JA"]),
        ] {
            let localization = bundle.appendingPathComponent("ja.lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: localization, withIntermediateDirectories: true)
            var propertyList = info
            propertyList["CFBundleIdentifier"] = identifier
            propertyList["CFBundleExecutable"] = "Fixture"
            propertyList["CFBundlePackageType"] = "APPL"
            propertyList["CFBundleDevelopmentRegion"] = "ja"
            try PropertyListSerialization.data(fromPropertyList: propertyList, format: .binary, options: 0)
                .write(to: bundle.appendingPathComponent("Info.plist"))
            try PropertyListSerialization.data(fromPropertyList: localized, format: .xml, options: 0)
                .write(to: localization.appendingPathComponent("InfoPlist.strings"))
        }

        let name = try NativePreviewStaging.appName(product: product, containingApp: hasContainingApp ? parent : nil,
            localization: "ja-JP")
        #expect(name == (hasContainingApp ? "Parent JA" : "Extension JA"))
    }

    @Test func preparingAppReplacesCollidingRendererExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let product = root.appendingPathComponent("Original.app", isDirectory: true)
        let helper = root.appendingPathComponent("Helper", isDirectory: true)
        let app = root.appendingPathComponent("Preview.app", isDirectory: true)
        try FileManager.default.createDirectory(at: product.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helper.appendingPathComponent("Frameworks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalExecutable = Data("original executable".utf8)
        let rendererExecutable = Data("renderer executable".utf8)
        let originalFramework = Data("original framework".utf8)
        let rendererFramework = Data("renderer framework".utf8)
        let resource = Data("source resource".utf8)
        try originalExecutable.write(to: product.appendingPathComponent("XcodeMCPPreviewRenderer"))
        try rendererExecutable.write(to: helper.appendingPathComponent("XcodeMCPPreviewRenderer"))
        try originalFramework.write(to: product.appendingPathComponent("Frameworks/libPreviewRuntime.dylib"))
        try rendererFramework.write(to: helper.appendingPathComponent("Frameworks/libPreviewRuntime.dylib"))
        try resource.write(to: product.appendingPathComponent("Assets.car"))
        let info = ["CFBundleIdentifier": "dev.lynnswap.Original", "CFBundleExecutable": "XcodeMCPPreviewRenderer",
                    "CFBundlePackageType": "APPL", "MinimumOSVersion": "27.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: product.appendingPathComponent("Info.plist"))

        try NativePreviewStaging.prepareApp(product: product, helper: helper, app: app)

        #expect(try Data(contentsOf: app.appendingPathComponent("XcodeMCPPreviewRenderer")) == rendererExecutable)
        #expect(try Data(contentsOf: app.appendingPathComponent("Frameworks/libPreviewRuntime.dylib")) == rendererFramework)
        #expect(try Data(contentsOf: app.appendingPathComponent("Assets.car")) == resource)
        let rawInfo = try unsafe PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil)
        let stagedInfo = try #require(rawInfo as? [String: Any])
        #expect(stagedInfo["CFBundleIdentifier"] as? String == "dev.lynnswap.Original")
        #expect(stagedInfo["CFBundleExecutable"] as? String == "XcodeMCPPreviewRenderer")
        #expect(try Data(contentsOf: product.appendingPathComponent("XcodeMCPPreviewRenderer")) == originalExecutable)
        #expect(try Data(contentsOf: helper.appendingPathComponent("XcodeMCPPreviewRenderer")) == rendererExecutable)
        #expect(try Data(contentsOf: product.appendingPathComponent("Frameworks/libPreviewRuntime.dylib")) == originalFramework)
    }

    @Test func rendererStartupOverridesQualifiedSettingsAndPreservesResources() throws {
        let originalScene: [String: Any] = ["UIApplicationSupportsMultipleScenes": true,
            "UISceneConfigurations": ["UIWindowSceneSessionRoleApplication": [["UISceneDelegateClassName": "Original.Scene"]]]]
        let input: [String: Any] = [
            "CFBundleIdentifier": "dev.lynnswap.Original",
            "CFBundleExecutable": "Original",
            "CFBundleExecutable-iphonesimulator~ipad": "OriginalTablet",
            "CFBundlePackageType": "FMWK",
            "CFBundlePackageType~ipad": "FMWK",
            "NSPrincipalClass": "Original.Application",
            "NSPrincipalClass-iphonesimulator": "Original.SimulatorApplication",
            "UIMainStoryboardFile": "Main",
            "UIMainStoryboardFile~ipad": "TabletMain",
            "UIApplicationSceneManifest": originalScene,
            "UIApplicationSceneManifest-iphonesimulator~ipad": originalScene,
            "NSExtension~ipad": ["NSExtensionPrincipalClass": "Original.Extension"],
            "MinimumOSVersion": "27.0",
            "CFBundleLocalizations": ["en", "ja"],
            "UIAppFonts": ["FixtureFont.otf"],
            "FixtureCustom": ["environment": "staging"],
        ]
        let output = NativePreviewStaging.rendererInfo(input)

        #expect(output["CFBundleExecutable"] as? String == "XcodeMCPPreviewRenderer")
        #expect(output["CFBundlePackageType"] as? String == "APPL")
        #expect(output["CFBundleExecutable-iphonesimulator~ipad"] == nil)
        #expect(output["CFBundlePackageType~ipad"] == nil)
        #expect(output["NSPrincipalClass"] == nil)
        #expect(output["NSPrincipalClass-iphonesimulator"] == nil)
        #expect(output["UIMainStoryboardFile"] == nil)
        #expect(output["UIMainStoryboardFile~ipad"] == nil)
        #expect(output["UIApplicationSceneManifest-iphonesimulator~ipad"] == nil)
        #expect(output["NSExtension~ipad"] == nil)
        let manifest = try #require(output["UIApplicationSceneManifest"] as? [String: Any])
        let configurations = try #require(manifest["UISceneConfigurations"] as? [String: [[String: String]]])
        #expect(manifest["UIApplicationSupportsMultipleScenes"] as? Bool == false)
        #expect(configurations["UIWindowSceneSessionRoleApplication"]?.first?["UISceneDelegateClassName"]
            == "XcodeMCPPreviewRenderer.PreviewRendererScene")
        #expect(output["MinimumOSVersion"] as? String == "27.0")
        #expect(output["CFBundleIdentifier"] as? String == "dev.lynnswap.Original")
        #expect(output["CFBundleLocalizations"] as? [String] == ["en", "ja"])
        #expect(output["UIAppFonts"] as? [String] == ["FixtureFont.otf"])
        #expect(output["FixtureCustom"] as? [String: String] == ["environment": "staging"])
    }

    @Test func timeoutPreservesCleanupFailure() async {
        let identifier = UUID().uuidString
        do {
            try await NativePreviewTool.withTimeout(seconds: 0) {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch is CancellationError {
                    throw NativeRuntimeError.invocation("failed to delete preview Simulator \(identifier): cleanup failed")
                }
            }
            Issue.record("Expected a rendering timeout")
        } catch {
            let description = String(describing: error)
            #expect(description.contains("Preview rendering exceeded 0 seconds"))
            #expect(description.contains("cleanup failed"))
            #expect(description.contains(identifier))
        }
    }

    @Test func snippetFallbackPreservesTheNativeInterruption() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = NativePreviewTool(installation: try NativeXcodeInstallation(developerDirectory: app), snippetResultType: 0)
        let input = Data(#"{"workspaceIdentifier":"workspace","sourceFilePath":"File.swift","purpose":"Compute","codeSnippet":"print(42)"}"#.utf8)
        let details = root.appendingPathComponent("RunCodeSnippet-ErrorDetails.txt")
        try Data("PreviewsServices.XPCError.Kind.connectionInterrupted".utf8).write(to: details)
        let native = try JSONSerialization.data(withJSONObject: [
            "type": "completed", "data": ["error": ["summary": "", "detailsPath": details.path]],
        ])
        let context = NativeToolContext(artifactsDirectory: root, artifactsRoot: root, conversationID: "snippet")
        let stream = try await tool.runCodeSnippet(input: input, context: context) {
            AsyncStream { continuation in
                continuation.yield(native)
                continuation.finish()
            }
        }
        var events: [Data] = []
        for await event in stream { events.append(event) }
        let failure = try nativeTestJSON(#require(events.last))
        #expect(try nativeTestField(failure, "type") == .string("error"))
        #expect(try nativeTestField(failure, "data", "error", "detailsPath") == .string(details.path))
        #expect(try nativeTestField(failure, "data", "error", "summary") == .string("""
            This Xcode installation could not resolve the source, destination or build settings for the snippet.
            The connection to Xcode’s preview service was interrupted while running the snippet.
            """))
    }

    @Test(arguments: [1, 2])
    func snippetPreservesNativePlaygroundResults(resultType: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = NativePreviewTool(installation: try NativeXcodeInstallation(developerDirectory: app), snippetResultType: resultType)
        let input = Data(#"{"workspaceIdentifier":"workspace","sourceFilePath":"File.swift","purpose":"Compute","codeSnippet":"1 + 2"}"#.utf8)
        let native = Data(#"{"type":"completed","data":{"executionResults":"3"}}"#.utf8)
        let context = NativeToolContext(artifactsDirectory: root, artifactsRoot: root, conversationID: "snippet")
        let stream = try await tool.runCodeSnippet(input: input, context: context) {
            AsyncStream { continuation in
                continuation.yield(native)
                continuation.finish()
            }
        }
        var events: [Data] = []
        for await event in stream { events.append(event) }
        #expect(events == [native])
    }

    @Test func unavailableInputContractPreservesNativeEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Frameworks/IDEFoundation.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = NativePreviewTool(installation: try NativeXcodeInstallation(developerDirectory: app))
        let input = try JSONEncoder().encode(PreviewInput(temporaryArtifactsPath: root.path, sourceFilePath: "ContentView.swift"))
        let nativeEvent = Data(#"{"type":"completed","data":{"native":true}}"#.utf8)
        let stream = try await tool.execute(inputType: PreviewInput.self, input: input, artifactsRoot: root) {
            AsyncStream { continuation in
                continuation.yield(nativeEvent)
                continuation.finish()
            }
        }
        var events: [Data] = []
        for await event in stream { events.append(event) }
        #expect(events == [nativeEvent])
    }

    private func previewAgent(in root: URL, helper: URL, platform: NativePreviewPlatform = .macOS) throws -> URL {
        let agent = root.appendingPathComponent("PreviewAgent.app")
        try FileManager.default.createDirectory(at: platform.resourcesDirectory(in: agent), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: platform.executableDirectory(in: agent), withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": "dev.lynnswap.PreviewAgent", "CFBundleName": "PreviewAgent",
            "CFBundleExecutable": "Original", "CFBundlePackageType": "APPL"]
        if platform == .iOS { info["UIDeviceFamily"] = [1, 2] }
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: platform.infoURL(in: agent))
        try FileManager.default.copyItem(at: helper.appendingPathComponent("XcodeMCPPreviewRenderer"),
            to: platform.executableDirectory(in: agent).appendingPathComponent("Original"))
        return agent
    }
}

private struct PreviewInput: Codable {
    let temporaryArtifactsPath: String
    let sourceFilePath: String
}
