import Foundation
import Logging

/// The directory, in memory, with a JSON file behind it.
actor Store {
    private(set) var directory: Directory
    private(set) var keys: KeyRing
    private let file: URL?
    private let logger: Logger

    /// Without a file, everything is gone at the next start.
    init(file: URL?, logger: Logger) throws {
        self.file = file
        self.logger = logger
        if let file, FileManager.default.fileExists(atPath: file.path) {
            // A file that can't be read stops the start: going on would replace it.
            directory = try JSONDecoder().decode(Directory.self, from: Data(contentsOf: file))
        } else {
            directory = SampleData.directory()
        }
        keys = try KeyRing(directory.keys)
        directory.keys = keys.keys.map(\.record)
        try Self.write(directory, to: file)
    }

    @discardableResult
    func update<Result: Sendable>(_ change: @Sendable (inout Directory) throws -> Result) throws -> Result {
        var changed = directory
        let result = try change(&changed)
        // Keep the file small: nobody refreshes a sign-in from long ago.
        if changed.grants.count > 500 { changed.grants.removeFirst(changed.grants.count - 500) }
        try Self.write(changed, to: file)
        directory = changed
        return result
    }

    func rotateKeys() throws {
        var rotated = keys
        try rotated.rotate()
        let records = rotated.keys.map(\.record)
        try update { $0.keys = records }
        keys = rotated
    }

    /// Back to the sample people. Applications stay, since their settings are
    /// copied into other systems. The next sync brings them back too.
    func resetPeople() throws {
        try update { directory in
            let sample = SampleData.directory()
            directory.users = sample.users
            directory.groups = sample.groups
            directory.grants = []
            directory.settings.automaticUserID = nil
            for index in directory.applications.indices { directory.applications[index].scim.groupIDs = nil }
        }
    }

    private static func write(_ directory: Directory, to file: URL?) throws {
        guard let file else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(directory).write(to: file, options: .atomic)
        // It holds the SCIM tokens of the applications.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
