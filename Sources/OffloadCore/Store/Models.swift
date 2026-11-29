import Foundation

/// Where an item came from.
public enum SourceKind: String, Codable, Sendable, CaseIterable {
    case file, image, note, chat, mail, calendar
}

/// Whose words an item holds. Saved material (screenshots, downloaded PDFs) is mostly about other
/// people; the user's own writing is the strongest evidence of who they are.
public enum Trust: String, Codable, Sendable {
    case authored        // the user wrote it (notes, drafts, documents they authored)
    case correspondence  // mail / chat conversations
    case schedule        // calendar snapshots
    case saved           // material the user kept but did not author
}

/// What reading an item came to. Nothing judges an item's content: everything with text is indexed.
public enum Verdict: String, Codable, Sendable {
    case survivor   // read and indexed
    case junk       // nothing to index (no text, or too little)
    case failed     // could not be read (retryable)
}

public struct ItemRecord: Sendable, Equatable {
    public var id: String
    public var bucket: String
    public var kind: SourceKind
    public var uri: String
    public var title: String
    public var itemDate: Date?
    public var fingerprint: String
    public var verdict: Verdict
    public var reason: String?
    public var trust: Trust
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String, bucket: String, kind: SourceKind, uri: String, title: String, itemDate: Date?,
        fingerprint: String, verdict: Verdict, reason: String? = nil,
        trust: Trust, createdAt: Date = Date(), updatedAt: Date = Date()
    ) {
        self.id = id; self.bucket = bucket; self.kind = kind; self.uri = uri; self.title = title
        self.itemDate = itemDate; self.fingerprint = fingerprint
        self.verdict = verdict; self.reason = reason; self.trust = trust
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

/// A piece of raw (already privacy-filtered) text that is indexed for retrieval.
public struct ChunkRecord: Sendable, Equatable {
    public var id: Int64
    public var itemID: String
    public var ord: Int
    public var text: String
    public init(id: Int64 = 0, itemID: String, ord: Int, text: String) {
        self.id = id; self.itemID = itemID; self.ord = ord; self.text = text
    }
}

/// A vector tagged with the embedding space it lives in. Vectors from different spaces are never
/// compared (a per-language model, for example, has one space per language).
public struct EmbeddedVector: Sendable, Equatable {
    public let space: String
    public let values: [Float]
    public init(space: String, values: [Float]) { self.space = space; self.values = values }
}

extension Array where Element == Float {
    var asData: Data { withUnsafeBufferPointer { Data(buffer: $0) } }
}

extension Data {
    var asFloats: [Float] {
        let n = count / MemoryLayout<Float>.size
        var out = [Float](repeating: 0, count: n)
        _ = out.withUnsafeMutableBytes { copyBytes(to: $0) }
        return out
    }
}
