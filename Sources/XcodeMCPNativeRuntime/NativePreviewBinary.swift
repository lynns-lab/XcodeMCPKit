import Foundation
import MachO.dyld.utils
import MachOArchiveKit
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

    private static func archive(at url: URL, architecture: String) throws -> ArchiveFile? {
        guard let header = try header(at: url, architecture: architecture), header.bytes == Data("!<arch>\n".utf8) else { return nil }
        return try ArchiveFile(url: url, headerStartOffset: header.offset, size: header.size)
    }

    static func archiveMemberIndices(at url: URL, architecture: String) throws -> Set<Int> {
        guard let archive = try archive(at: url, architecture: architecture) else { return [] }
        return Set(archive.members.indices.map { $0 + 1 })
    }

    static func archiveObjects(in file: URL, architecture: String, including: (Int, String) -> Bool) throws
        -> [(index: Int, name: String, data: Data)] {
        guard let archive = try archive(at: file, architecture: architecture) else { return [] }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let offset = archive.headerStartOffset
        return try archive.members.enumerated().compactMap { index, member in
            let name = member.name(in: archive)
            guard including(index + 1, name) else { return nil }
            guard let start = member.dataOffset(in: archive) else { throw ObjectArchiveKitError.invalidHeader }
            let end = member.offset + ArchiveMemberHeader.layoutSize + member.header.size
            guard start <= end, end <= bytes.count - offset else { throw ObjectArchiveKitError.invalidHeader }
            return (index + 1, name, bytes[(offset + start)..<(offset + end)])
        }
    }

    // libtool flattens nested archives. ld reports one-based member indices
    // in the outer archive, and distinct input objects can have the same name.
    static func mergedMembers(in output: URL, loaded: Set<Int>, inputs: [URL], architecture: String) throws
        -> (objects: Set<URL>, archives: [URL: Set<Int>]) {
        guard !inputs.isEmpty else { return ([], [:]) }
        let active = try archiveObjects(in: output, architecture: architecture) { index, _ in loaded.contains(index) }
        let byName = Dictionary(grouping: active, by: \.name)
        var files = Set<URL>()
        var archives: [URL: Set<Int>] = [:]
        for input in inputs {
            if let matches = byName[input.lastPathComponent],
               let header = try header(at: input, architecture: architecture), header.bytes != Data("!<arch>\n".utf8) {
                let bytes = try Data(contentsOf: input, options: .mappedIfSafe)
                let size = header.size ?? bytes.count
                guard size <= bytes.count - header.offset else { throw ObjectArchiveKitError.invalidHeader }
                let object = bytes[header.offset..<(header.offset + size)]
                if matches.contains(where: { $0.data == object }) { files.insert(input) }
                continue
            }
            let candidates = try archiveObjects(in: input, architecture: architecture) { _, name in byName[name] != nil }
            for object in candidates where byName[object.name]?.contains(where: { $0.data == object.data }) == true {
                archives[input, default: []].insert(object.index)
            }
        }
        return (files, archives)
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

    static func sections(in file: MachOFile, at url: URL, segment: String, names: Set<String>) throws -> [String: Data] {
        let sections = file.sections64.filter {
            $0.segmentName == segment && names.contains($0.sectionName) && $0.offset != 0
        }
        guard !sections.isEmpty else { return [:] }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var result: [String: Data] = [:]
        for section in sections {
            let (start, overflowed) = file.headerStartOffset.addingReportingOverflow(section.offset)
            guard !overflowed, start >= 0, start <= data.count,
                  let size = Int(exactly: section.layout.size), size <= data.count - start else {
                throw NativeRuntimeError.unsupportedContract("The section \(segment),\(section.sectionName) is truncated: \(url.path)")
            }
            result[section.sectionName] = data.subdata(in: start..<(start + size))
        }
        return result
    }

    private typealias Header = (bytes: Data, offset: Int, cpu: CPUType, size: Int?)

    private static func file(at url: URL, header: Header) throws -> MachOFile? {
        guard magic(of: header.bytes.prefix(4))?.is64BitMach == true else { return nil }
        let file = try MachOFile(url: url, headerStartOffset: header.offset)
        guard file.header.cpuType == header.cpu else { return nil }
        return file
    }

    // A universal container can hold archives or Mach-O images. Inspect the
    // selected slice before passing any payload to the Mach-O reader.
    private static func header(at url: URL, architecture: String) throws -> Header? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 8), bytes.count == 8 else { return nil }
        let cpu: CPUType = architecture.hasPrefix("x86_64") ? .x86_64 : .arm64
        guard magic(of: bytes.prefix(4))?.isFat == true else {
            return (bytes, 0, cpu, nil)
        }
        guard case .fat(let universal) = try MachOKit.loadFromFile(url: url) else { return nil }
        let slices = universal.arches.filter { $0.cpuType == cpu }
        let generic: CPUSubType = cpu == .x86_64 ? .x86(.x86_64_all) : .arm64(.arm64_all)
        var type = cpu_type_t()
        var subtype = cpu_subtype_t()
        let known = unsafe macho_cpu_type_for_arch_name(architecture, &type, &subtype)
        let requested = known ? CPU(typeRawValue: type, subtypeRawValue: subtype).subtype : nil
        let exact = requested.flatMap { requested in slices.first { $0.cpuSubType == requested } }
        guard let slice = exact ?? slices.first(where: { $0.cpuSubType == generic }) ?? slices.first,
              let offset = Int(exactly: slice.offset), let size = Int(exactly: slice.size), size >= 8 else { return nil }
        try handle.seek(toOffset: slice.offset)
        guard let data = try handle.read(upToCount: 8), data.count == 8 else { return nil }
        return (data, offset, cpu, size)
    }

    /// The magic in a file's first four bytes, read as a little-endian word like the Mach-O loader does.
    private static func magic(of data: Data) -> Magic? {
        Magic(rawValue: data.reversed().reduce(0) { $0 << 8 | UInt32($1) })
    }
}
