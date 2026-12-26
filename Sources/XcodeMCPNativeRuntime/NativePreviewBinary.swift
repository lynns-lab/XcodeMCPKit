import Foundation
import MachOKit

@safe
@MainActor
enum NativePreviewBinary {
    struct PreviewSymbols: Sendable {
        let registryNames: [String]
        let programRootNames: [String]
    }

    static func previewSymbols(in libraries: [URL]) throws -> PreviewSymbols {
        var registries: Set<String> = []
        var roots: Set<String> = []
        let mainSuffix = "5$mainyyFZ"
        for library in libraries {
            guard let image = try file(at: library) else {
                throw NativeRuntimeError.unsupportedContract("The preview library has no arm64 Mach-O image: \(library.path)")
            }
            guard let symbols = image.symbols64 else { continue }
            for symbol in symbols {
                guard symbol.nlist.flags?.stab == nil else { continue }
                let name = symbol.name
                guard name.hasPrefix("_$s") else { continue }
                if name.hasSuffix("VMn"), name.contains("fMu_") {
                    registries.insert(String(name.dropFirst(3).dropLast(2)))
                }
                if name.hasSuffix(mainSuffix), let type = symbol.nlist.flags?.type,
                   type != .undf, type != .pbud {
                    roots.insert(String(name.dropFirst(3).dropLast(mainSuffix.count)))
                }
            }
        }
        return PreviewSymbols(registryNames: registries.sorted(), programRootNames: roots.sorted())
    }

    static func isStaticArchive(at url: URL, architecture: String = "arm64") throws -> Bool {
        try header(at: url, architecture: architecture)?.bytes == Data("!<arch>\n".utf8)
    }

    static func isStaticLibrary(at url: URL, architecture: String = "arm64", includingArchives: Bool = true) throws -> Bool {
        guard let header = try header(at: url, architecture: architecture) else { return false }
        if header.bytes == Data("!<arch>\n".utf8) { return includingArchives }
        // Clang's -flto objects contain wrapped or raw LLVM bitcode.
        if header.bytes.starts(with: [0xDE, 0xC0, 0x17, 0x0B]) || header.bytes.starts(with: [0x42, 0x43, 0xC0, 0xDE]) { return true }
        return try file(at: url, header: header)?.header.fileType == .object
    }

    static func isDynamicLibrary(at url: URL, architecture: String = "arm64") throws -> Bool {
        try dynamicLibrary(at: url, architecture: architecture) != nil
    }

    static func dynamicLibrary(at url: URL, architecture: String = "arm64") throws -> (identifier: String, dependencies: [String], rpaths: [String])? {
        do {
            guard let image = try file(at: url, architecture: architecture), image.header.fileType == .dylib else { return nil }
            return (image.imagePath, image.dependencies.map(\.dylib.name), image.rpaths)
        }
        catch MachOKitError.invalidMagic { return nil }
    }

    static func matches(_ source: URL, _ candidate: URL, architecture: String = "arm64") throws -> Bool {
        guard let sourceFile = try file(at: source, architecture: architecture),
              let candidateFile = try file(at: candidate, architecture: architecture) else { return false }
        if let sourceUUID = sourceFile.loadCommands.info(of: LoadCommand.uuid)?.uuid,
           let candidateUUID = candidateFile.loadCommands.info(of: LoadCommand.uuid)?.uuid {
            // Signing can change bytes while preserving the built image's UUID.
            return sourceUUID == candidateUUID
        }
        return try Data(contentsOf: source, options: .mappedIfSafe) == Data(contentsOf: candidate, options: .mappedIfSafe)
    }

    static func file(at url: URL, architecture: String = "arm64") throws -> MachOFile? {
        guard let header = try header(at: url, architecture: architecture) else { return nil }
        return try file(at: url, header: header)
    }

    private static func file(at url: URL, header: (bytes: Data, offset: Int, cpu: CPUType)) throws -> MachOFile? {
        guard magic(of: header.bytes.prefix(4))?.is64BitMach == true else { return nil }
        let file = try MachOFile(url: url, headerStartOffset: header.offset)
        guard file.header.cpuType == header.cpu else { return nil }
        return file
    }

    // A universal container can hold archives or Mach-O images. Inspect the
    // selected slice before passing any payload to the Mach-O reader.
    private static func header(at url: URL, architecture: String) throws -> (bytes: Data, offset: Int, cpu: CPUType)? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 8), bytes.count == 8 else { return nil }
        let cpu: CPUType = architecture.hasPrefix("x86_64") ? .x86_64 : .arm64
        guard magic(of: bytes.prefix(4))?.isFat == true else {
            return (bytes, 0, cpu)
        }
        guard case .fat(let universal) = try MachOKit.loadFromFile(url: url) else { return nil }
        let slices = universal.arches
        let subtype: CPUSubType = cpu == .x86_64 ? .x86(.x86_64_all) : .arm64(.arm64_all)
        guard let slice = slices.first(where: { $0.cpuSubType == subtype }) ?? slices.first(where: { $0.cpuType == cpu }),
              let offset = Int(exactly: slice.offset), slice.size >= 8 else { return nil }
        try handle.seek(toOffset: slice.offset)
        guard let data = try handle.read(upToCount: 8), data.count == 8 else { return nil }
        return (data, offset, cpu)
    }

    /// The magic in a file's first four bytes, read as a little-endian word like the Mach-O loader does.
    private static func magic(of data: Data) -> Magic? {
        Magic(rawValue: data.reversed().reduce(0) { $0 << 8 | UInt32($1) })
    }
}
