import Foundation

/// Lightweight reference to one source item. Listing must not read item bodies: the pipeline lists everything, skips
/// refs whose `fingerprint` is unchanged, and only then calls `load` for the rest.
public struct WorkItemRef: Sendable {
    /// Stable identifier within the bucket (a path, chat window id, Message-ID, ...).
    public var key: String
    /// Changes whenever the content changes.
    public var fingerprint: String
    public var date: Date?
    public var title: String
    /// Location of the original, shown to the user and the agent.
    public var uri: String
    public var trust: Trust

    public init(key: String, fingerprint: String, date: Date?, title: String, uri: String, trust: Trust) {
        self.key = key; self.fingerprint = fingerprint; self.date = date; self.title = title
        self.uri = uri; self.trust = trust
    }
}

/// The other party of a chat slice.
public struct ConversationInfo: Sendable {
    public var name: String
    public var isGroup: Bool
    public init(name: String, isGroup: Bool) { self.name = name; self.isGroup = isGroup }
}

/// Content returned by `Connector.load`.
public enum ItemContent: Sendable {
    case text(String)
    /// `Name: message` lines in chronological order; the user's own lines are labelled "Me".
    case conversation(lines: [String], info: ConversationInfo)
}

/// A source of items to index (a folder, Mail, a chat app, ...).
public protocol Connector: Sendable {
    /// Namespace for this source's items, e.g. `files:/Users/me/Documents`.
    var bucket: String { get }
    var kind: SourceKind { get }
    /// True when `list()` returns every current item, so items missing from it can be deleted.
    var listsAllItems: Bool { get }
    func list() async throws -> [WorkItemRef]
    /// Fills in what `list()` leaves out to stay cheap (title, date), for a ref that is about to be indexed.
    func details(_ ref: WorkItemRef) -> WorkItemRef
    func load(_ ref: WorkItemRef) async throws -> ItemContent
}

public extension Connector {
    func details(_ ref: WorkItemRef) -> WorkItemRef { ref }
}

/// A connector that can list part of its source, so live sync (`FolderWatcher` -> `IngestPipeline.sync`) can apply a
/// change without a full walk.
public protocol PathScopedConnector: Connector {
    /// Maps a file system path to this connector's key form, or nil when the path is outside the source or would be
    /// excluded from a full listing (hidden, in a skipped folder). Does no I/O, so it can filter event bursts cheaply.
    func scopedPath(for path: String) -> String?
    /// Returns what `list()` would return for `path` alone: the file, or every eligible file beneath a folder. Empty
    /// when the path no longer exists. Throws when the source as a whole is unreadable, so callers do not mistake that
    /// for deletion.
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
