import Foundation

// Standalone workload support, compiled identically against old and new Core.
enum BenchmarkFixtureRoot {
    static func resolve(for key: String, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        guard let raw = environment[key] else { return FileManager.default.temporaryDirectory }
        var directory: ObjCBool = false
        guard !raw.isEmpty, raw.hasPrefix("/"), !raw.utf8.contains(0),
              FileManager.default.fileExists(atPath: raw, isDirectory: &directory), directory.boolValue,
              FileManager.default.isWritableFile(atPath: raw) else {
            throw NSError(domain: "TraceVerification", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "\(key) must name an existing, writable absolute directory"])
        }
        return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
    }
}
