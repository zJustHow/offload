import CryptoKit
import Foundation

/// SHA-256 helpers and stable identifiers.
public enum Hashing {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String { sha256Hex(Data(string.utf8)) }

    /// Returns a 24-hex-character identifier derived from `parts`; short enough to read in logs, with negligible
    /// collision odds at personal-data scale.
    public static func stableID(_ parts: String...) -> String {
        String(sha256Hex(parts.joined(separator: "\u{1F}")).prefix(24))
    }
}

/// Conversions between `Date` and the database's time representation.
public enum Clock {
    /// Seconds since 1970, the time unit used throughout the database.
    public static func epoch(_ date: Date) -> Double { date.timeIntervalSince1970 }
    public static func date(_ epoch: Double) -> Date { Date(timeIntervalSince1970: epoch) }
}
