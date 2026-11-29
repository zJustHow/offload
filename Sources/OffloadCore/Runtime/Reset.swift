import Foundation

/// Deletes data Offload has stored. Never touches the user's source files.
public enum Reset {
    public struct Options: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// The database (index, read state, suggestions), Gmail metadata cache, cycle history and writing style; the
        /// next run rebuilds them.
        public static let index = Options(rawValue: 1 << 0)
        public static let settings = Options(rawValue: 1 << 1)
        /// API keys and the Google sign-in stored in the Keychain (the accounts in `keychainAccounts`).
        public static let secrets = Options(rawValue: 1 << 3)
        public static let schedule = Options(rawValue: 1 << 4)
        public static let logs = Options(rawValue: 1 << 5)
        public static let everything: Options = [.index, .settings, .secrets, .schedule, .logs]
    }

    static let keychainAccounts = ["google-oauth", "triage-app", "knowledge-app", "assistant-app", "embedding",
                                   "triage-openai", "knowledge-openai", "assistant-openai", "triage-anthropic", "knowledge-anthropic", "assistant-anthropic"]

    public static func perform(
        _ options: Options, paths: AppPaths,
        removeSchedule: () throws -> Void = { try LaunchAgent.uninstall() },
        removeSecret: (String) -> Void = { Keychain.delete(account: $0) }
    ) throws {
        let fm = FileManager.default
        if options.contains(.index) {
            for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: paths.database.path + suffix) }
            for name in ["gmail-metadata.json", "history.jsonl", paths.writingStyle.lastPathComponent] { try? fm.removeItem(at: paths.support.appendingPathComponent(name)) }
        }
        if options.contains(.settings) { try? fm.removeItem(at: paths.config) }
        if options.contains(.secrets) { keychainAccounts.forEach(removeSecret) }
        if options.contains(.schedule) { try removeSchedule() }
        if options.contains(.logs) { try? fm.removeItem(at: paths.logs) }
    }
}
