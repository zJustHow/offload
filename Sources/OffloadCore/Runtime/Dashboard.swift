import Foundation

/// Dashboard text and status logic, kept out of the UI so it can be unit-tested.
public enum Dashboard {
    /// Returns whether a source can be read now, with a short reason.
    public static func sourceStatus(bucket: String, itemCount: Int, hasFullDiskAccess: Bool, hasCalendarAccess: Bool, isSignedInToGoogle: Bool) -> (status: HealthItem.Status, detail: String) {
        let needsFDA = bucket == "applenotes" || bucket == "imessage" || bucket == "whatsapp" || bucket.hasPrefix("mail:")
        if needsFDA, !hasFullDiskAccess { return (.needsAction, "Needs Full Disk Access") }
        if bucket == "calendar:apple", !hasCalendarAccess { return (.needsAction, "Needs Calendar access") }
        if bucket == "gmail" || bucket == "calendar:google", !isSignedInToGoogle { return (.needsAction, "Sign in to Google") }
        return (.ok, itemCount == 0 ? "Not read yet" : "Up to date")
    }

    /// Returns the SF Symbol name for a source bucket.
    public static func symbol(forBucket b: String) -> String {
        switch true {
        case b.hasPrefix("files:"): return "folder"
        case b == "imessage": return "message"
        case b == "whatsapp": return "bubble.left.and.bubble.right"
        case b.hasPrefix("mail:"): return "envelope"
        case b.hasPrefix("calendar:"): return "calendar"
        case b == "applenotes": return "note.text"
        case b.hasPrefix("siyuan:"): return "books.vertical"
        case b == "gmail": return "tray"
        default: return "doc"
        }
    }

    /// Returns a one-line summary of a finished cycle.
    public static func activityText(_ r: CycleRecord) -> String {
        func plural(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        var s: String
        if r.cancelled { s = "Stopped early after reading \(plural(r.kept, "item"))." }
        else if r.kept == 0 { s = "Checked for new items; nothing new." }
        else { s = "Read \(plural(r.kept, "new item"))." }
        if let w = r.warnings.first { s += " " + String(w.prefix(90)) }
        return s
    }

    /// Returns the user-facing title of an agent step (see `AgentActivity`).
    public static func stepDescription(_ a: AgentAction) -> String { AgentActivity.title(a) }
}

/// Converts errors into actionable user-facing messages.
public enum ErrorText {
    /// Returns a short, actionable message for `error`; unrecognized errors are truncated to 220 characters.
    public static func friendly(_ error: Error) -> String {
        let text = "\(error)"
        let lower = text.lowercased()
        if lower.contains("usage limit") { return "Your usage limit was reached. Try again later." }
        if lower.contains("not logged in") || lower.contains("auth login") || lower.contains("codex login") { return text }
        if lower.contains("command was not found") || (lower.contains("not found") && lower.contains("claude")) { return "The model's command-line tool isn't installed. Choose another model in Settings." }
        if lower.contains("could not connect") || lower.contains("offline") || lower.contains("network") || lower.contains("timed out") { return "Couldn't reach the model. Check your connection and try again." }
        if lower.contains("unavailable") && lower.contains("apple") { return "The built-in model isn't available. Turn on Apple Intelligence in System Settings, or choose another model." }
        return String(text.prefix(220))
    }
}
