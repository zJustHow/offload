import Foundation

/// One-time sample of the user's writing: their own "Me:" chat lines, copied verbatim with no model involved. Stored
/// as an editable, unindexed file (`AppPaths.writingStyle`, mode 0600) and read only by the reply drafter.
public enum WritingStyle {
    /// Returns the file's trimmed contents, or nil if missing or empty.
    public static func read(at url: URL) -> String? {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Returns up to `limit` of the user's chat lines, spread across chats, skipping lines outside 12–280 characters,
    /// redacted lines, and duplicates. Returns nil if fewer than 8 qualify.
    public static func samples(from store: KnowledgeStore, limit: Int = 40) throws -> [String]? {
        let chunks = try store.db.query(
            "SELECT c.item_id, c.text FROM chunks c JOIN items i ON i.id = c.item_id WHERE i.kind = 'chat' AND i.verdict = 'survivor' ORDER BY c.id", []
        ) { ($0.text(0), $0.text(1)) }
        var byChat: [String: [String]] = [:]
        var seen = Set<String>()
        for (item, text) in chunks {
            for line in text.components(separatedBy: "\n") where line.hasPrefix("Me: ") {
                let body = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                guard (12...280).contains(body.count), !body.contains("[REDACTED"), seen.insert(body.lowercased()).inserted else { continue }
                byChat[item, default: []].append(body)
            }
        }
        // Round-robin over chats so one long conversation does not dominate.
        var picked: [String] = []
        var index = 0
        let keys = byChat.keys.sorted()
        while picked.count < limit, !keys.isEmpty {
            var added = false
            for k in keys where index < byChat[k]!.count && picked.count < limit { picked.append(byChat[k]![index]); added = true }
            if !added { break }
            index += 1
        }
        return picked.count >= 8 ? picked : nil
    }

    /// Writes the sample file if none exists; never overwrites, even a file the user emptied. Returns true if written.
    @discardableResult
    public static func createIfNeeded(at target: URL, store: KnowledgeStore) throws -> Bool {
        if FileManager.default.fileExists(atPath: target.path) { return false }
        guard let samples = try samples(from: store) else { return false }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = "# Writing examples\n\nMessages you sent, used to match your voice when drafting replies. Edit freely.\n\n" + samples.map { "- \($0)" }.joined(separator: "\n") + "\n"
        try body.write(to: target, atomically: true, encoding: .utf8)
        // Owner-only, like the database: it contains the user's messages.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return true
    }
}
