import Foundation

/// A cheap description of one unit of source material. Listing must not read file bodies, message
/// databases in full, etc.: the pipeline lists everything, drops what it has already processed
/// (same `fingerprint`), and only then asks the connector to `load` the rest.
public struct WorkItemRef: Sendable {
    public var key: String          // stable inside the bucket: a path, a chat window id, a message-id...
    public var fingerprint: String  // changes whenever the content changes
    public var date: Date?
    public var title: String
    public var uri: String          // where the original lives, shown to the user and the agent
    public var trust: Trust

    public init(key: String, fingerprint: String, date: Date?, title: String, uri: String, trust: Trust) {
        self.key = key; self.fingerprint = fingerprint; self.date = date; self.title = title
        self.uri = uri; self.trust = trust
    }
}

/// Who a chat slice is with.
public struct ConversationInfo: Sendable {
    public var name: String
    public var isGroup: Bool
    public init(name: String, isGroup: Bool) { self.name = name; self.isGroup = isGroup }
}

public enum ItemContent: Sendable {
    case text(String)
    /// `Name: message` lines in time order; the user's own lines are labelled "Me".
    case conversation(lines: [String], info: ConversationInfo)
}

public protocol Connector: Sendable {
    /// Namespace for this source's items, e.g. `files:/Users/me/Documents`.
    var bucket: String { get }
    var kind: SourceKind { get }
    /// True when `list()` returns every current item, so items that vanished can be deleted.
    var listsAllItems: Bool { get }
    func list() async throws -> [WorkItemRef]
    func load(_ ref: WorkItemRef) async throws -> ItemContent
}

/// A connector that can re-read just part of its source, so a change on disk can be applied
/// without walking everything again. Used by live sync (`FolderWatcher` -> `IngestPipeline.sync`).
public protocol PathScopedConnector: Connector {
    /// Maps a path reported by the file system to the form this connector uses for item keys, or
    /// nil when the path is outside the source or is something a full listing would never include
    /// (hidden, inside a skipped folder). Does no I/O, so it is cheap enough to filter event storms.
    func scopedPath(for path: String) -> String?
    /// What a full `list()` would return for `path` alone: the file itself, or every eligible file
    /// beneath a folder. Empty when the path no longer exists. Throws when the whole source is
    /// unreadable, which callers must not mistake for "everything was deleted".
    func refs(under path: String) throws -> [WorkItemRef]
}

public enum ConnectorError: Error, CustomStringConvertible {
    case unreadable(String)
    case permissionDenied(String)
    public var description: String {
        switch self {
        case .unreadable(let m): return "unreadable: \(m)"
        case .permissionDenied(let m): return "permission denied: \(m)"
        }
    }
}
