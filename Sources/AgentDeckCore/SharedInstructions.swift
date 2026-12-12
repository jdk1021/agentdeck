import Foundation

public struct SharedInstructions {
    public struct Result {
        public let document: URL
        public let backups: [URL]
    }

    let store: DiskStore
    private let files = FileManager.default
    private static let providers = ["codex", "claude", "grok"]

    static func filename(for provider: String) -> String? {
        switch provider {
        case "codex", "grok": return "AGENTS.md"
        case "claude": return "CLAUDE.md"
        default: return nil
        }
    }

    func link(accountHomes: [String: [URL]]) throws -> Result {
        try store.locked(store.paths.root.appendingPathComponent("instructions")) {
            let document = store.paths.home.appendingPathComponent(".agents/AGENTS.md")
            let links = Self.providers.flatMap { provider -> [(path: URL, destination: URL)] in
                guard let filename = Self.filename(for: provider) else { return [] }
                let primaryHome = store.paths.home.appendingPathComponent("." + provider)
                let homes = (accountHomes[provider] ?? []).filter { directoryExists($0) }
                guard directoryExists(primaryHome) || !homes.isEmpty else { return [] }
                let primary = primaryHome.appendingPathComponent(filename)
                return [(primary, document)] + homes.map { ($0.appendingPathComponent(filename), primary) }
            }

            for (path, _) in links {
                if let type = try itemType(path), type != .typeRegular && type != .typeSymbolicLink {
                    throw DeckError.message("Expected an instructions file at \(path.path)")
                }
            }
            let current = try readInstructions(document)
            if current == nil, try itemType(document) != nil {
                throw DeckError.message("Expected an instructions file at \(document.path)")
            }
            if current == nil || current.map(isBlank) == true {
                let seed = try links.compactMap { try readInstructions($0.path) }.first { !isBlank($0) }
                try files.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
                if current == nil {
                    try (seed ?? Data()).write(to: document, options: .withoutOverwriting)
                } else if let seed {
                    try seed.write(to: document.resolvingSymlinksInPath(), options: .atomic)
                }
            }

            let backups = try links.compactMap { path, destination in
                try installLink(at: path, to: destination)
            }
            return Result(document: document, backups: backups)
        }
    }

    private func directoryExists(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return files.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private func itemType(_ url: URL) throws -> FileAttributeType? {
        do { return try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch CocoaError.fileNoSuchFile { return nil }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func readInstructions(_ path: URL) throws -> Data? {
        let source = path.resolvingSymlinksInPath()
        guard try itemType(source) == .typeRegular else { return nil }
        return try Data(contentsOf: source)
    }

    private func isBlank(_ data: Data) -> Bool {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func installLink(at path: URL, to destination: URL) throws -> URL? {
        if let target = try? files.destinationOfSymbolicLink(atPath: path.path),
           URL(fileURLWithPath: target, relativeTo: path.deletingLastPathComponent())
               .standardizedFileURL.path == destination.standardizedFileURL.path {
            return nil
        }
        let parent = path.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        var backup: URL?
        if try itemType(path) != nil {
            var candidate = path.appendingPathExtension("bak")
            var index = 1
            while try itemType(candidate) != nil {
                candidate = path.appendingPathExtension("\(index).bak")
                index += 1
            }
            try files.moveItem(at: path, to: candidate)
            backup = candidate
        }
        do {
            try files.createSymbolicLink(at: path, withDestinationURL: destination)
        } catch {
            if let backup { try? files.moveItem(at: backup, to: path) }
            throw error
        }
        return backup
    }
}
