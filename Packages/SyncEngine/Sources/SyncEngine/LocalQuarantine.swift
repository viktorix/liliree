import Core
import Foundation

/// Preserves the original object with one move, never decoding, copying or deleting its bytes.
enum LocalQuarantine {
    static func originalPath(for quarantinePath: String) -> String? {
        let parts = quarantinePath.split(separator: "/")
        guard parts.count == 3, parts[0] == "quarantine",
              let key = parts[2].split(separator: ".").first else { return nil }
        return parts[1] == "root" ? "shared.json" : "\(parts[1])/\(key).json"
    }

    static func existingPaths(in directory: URL) -> Set<String> {
        let root = directory.appendingPathComponent("quarantine", isDirectory: true)
        var result = Set<String>()
        for kind in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? FileManager.default.contentsOfDirectory(at: kind, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "json" {
                result.insert("quarantine/\(kind.lastPathComponent)/\(file.lastPathComponent)")
            }
        }
        return result
    }

    static func move(_ path: String, directory: URL, failMoves: Set<String>, now: Date = .now) throws -> String {
        if failMoves.contains(path) { throw SyncEngineError.unreadableLocalFile(path) }
        let source = directory.appendingPathComponent(path)
        let kind = path == "shared.json" ? "root" : String(path.split(separator: "/")[0])
        let key = source.deletingPathExtension().lastPathComponent
        let destinationDirectory = directory.appendingPathComponent("quarantine/\(kind)", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        var timestamp = now
        var destination: String
        repeat {
            destination = "quarantine/\(kind)/\(key).\(SyncJSON.dateString(timestamp)).json"
            timestamp = timestamp.addingTimeInterval(0.001)
        } while FileManager.default.fileExists(atPath: directory.appendingPathComponent(destination).path)
        try FileManager.default.moveItem(at: source, to: directory.appendingPathComponent(destination))
        return destination
    }

    static func clearFingerprint(_ path: String, folder: String,
                                 records: inout [String: ProgressRecord], shared: inout SharedState) {
        let key = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        if path.hasPrefix("progress/") { records[key]?.fingerprint = nil }
        for remote in shared.fingerprints.keys {
            if remote == folder + "/" + path
                || (path.hasPrefix("stats/") && remote.hasPrefix(folder + "/stats/" + key + "/"))
                || (path.hasPrefix("identities/") &&
                    (remote == folder + "/progress/\(key).json" || remote == folder + "/markers/\(key).json"
                     || remote == folder + "/metadata/\(key).json" || remote == folder + "/links/\(key).json"
                     || remote.hasPrefix(folder + "/stats/\(key)/"))) {
                shared.fingerprints[remote] = nil
            }
        }
        if path.hasPrefix("identities/") { records[key]?.fingerprint = nil }
    }

    static func recover(_ path: String, directory: URL, folder: String, failMoves: Set<String>,
                        records: inout [String: ProgressRecord], shared: inout SharedState, issues: inout LocalFileIssues) {
        do {
            let moved = try move(path, directory: directory, failMoves: failMoves)
            issues.quarantined.insert(moved)
            issues.needsRefill.insert(path)
            issues.unreadable.remove(path)
            LocalCacheFiles.clear(path, records: &records, shared: &shared)
            clearFingerprint(path, folder: folder, records: &records, shared: &shared)
        } catch {
            // Only a failed move keeps the original path blocked.
            issues.unreadable.insert(path)
        }
    }
}
