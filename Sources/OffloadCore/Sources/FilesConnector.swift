import Foundation
import PDFKit

/// Reads documents, notes and images from a folder the user chose.
///
/// Plain text, Markdown and HTML are read directly, PDFs through PDFKit, `.docx` and `.pptx` through `OfficeText`,
/// and images through Vision OCR, so an image is indexed as its recognized text. Symlinks, hidden files, packages and
/// `skippedDirectories` are not followed.
public struct FilesConnector: Connector {
    public let root: URL
    public let kind: SourceKind = .file
    public var bucket: String { "files:" + root.path }
    public let listsAllItems = true
    public var maxFileBytes = 25 * 1024 * 1024
    public var maxTextChars = 200_000

    static let authoredExtensions: Set<String> = ["md", "markdown", "txt", "org", "text"]
    static let savedTextExtensions: Set<String> = ["html", "htm", "pdf", "docx", "pptx", "csv", "json"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif", "webp"]
    static let skippedDirectories: Set<String> = ["node_modules", ".git", "Library", "build", "DerivedData", ".build", "__pycache__", "venv", ".venv"]

    /// `root` with symlinks resolved. The directory walk and FSEvents both report real paths (`/private/var/...` for a
    /// folder chosen as `/var/...`) and item keys use them, so a path from either maps to the same item.
    let realRoot: String

    public init(root: URL) {
        self.root = root
        self.realRoot = Self.realPath(root.path)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public func list() async throws -> [WorkItemRef] { try scan() }

    /// Synchronous because `FileManager.DirectoryEnumerator` cannot be iterated from async code.
    func scan() throws -> [WorkItemRef] {
        guard FileManager.default.fileExists(atPath: root.path) else { throw ConnectorError.unreadable("folder not found: \(root.path)") }
        return try walk(root)
    }

    static let fileKeys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]

    private func walk(_ start: URL) throws -> [WorkItemRef] {
        let keys = Self.fileKeys
        guard let walker = FileManager.default.enumerator(
            at: start, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { throw ConnectorError.unreadable(start.path) }

        var refs: [WorkItemRef] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true { walker.skipDescendants(); continue }
            if values?.isDirectory == true {
                if Self.skippedDirectories.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true, let ref = fileRef(url, values) else { continue }
            refs.append(ref)
        }
        return refs
    }

    /// Returns the ref for a regular file, or nil when its extension is unsupported or it is empty or over
    /// `maxFileBytes`.
    private func fileRef(_ url: URL, _ values: URLResourceValues?) -> WorkItemRef? {
        let ext = url.pathExtension.lowercased()
        let isImage = Self.imageExtensions.contains(ext)
        guard Self.authoredExtensions.contains(ext) || Self.savedTextExtensions.contains(ext) || isImage else { return nil }
        let size = values?.fileSize ?? 0
        if size == 0 || size > maxFileBytes { return nil }
        let mtime = values?.contentModificationDate
        return WorkItemRef(
            key: url.path,
            fingerprint: "\(size)-\(Int(mtime?.timeIntervalSince1970 ?? 0))",
            date: mtime, title: url.deletingPathExtension().lastPathComponent, uri: url.path,
            trust: Self.authoredExtensions.contains(ext) ? .authored : .saved)
    }
}

// MARK: - Scoped reads (live sync)

extension FilesConnector: PathScopedConnector {
    public func scopedPath(for path: String) -> String? {
        // Accept the folder as configured or its real path as reported by the file system.
        guard let rel = Self.relative(path, to: realRoot) ?? Self.relative(path, to: root.path) else { return nil }
        let parts = rel.split(separator: "/").map(String.init)
        // Mirror the enumerator: skip hidden entries and anything under `skippedDirectories`.
        if parts.contains(where: { $0.hasPrefix(".") || Self.skippedDirectories.contains($0) }) { return nil }
        return parts.reduce(URL(fileURLWithPath: realRoot)) { $0.appendingPathComponent($1) }.path
    }

    public func refs(under path: String) throws -> [WorkItemRef] {
        guard FileManager.default.fileExists(atPath: root.path) else { throw ConnectorError.unreadable("folder not found: \(root.path)") }
        guard let scoped = scopedPath(for: path) else { return [] }
        let url = URL(fileURLWithPath: scoped)
        // A full scan never descends into symlinks or packages (.app, .rtfd, ...), so neither does this.
        for ancestor in Self.ancestors(of: url, below: URL(fileURLWithPath: realRoot)) {
            let v = try? ancestor.resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey])
            if v?.isSymbolicLink == true || v?.isPackage == true { return [] }
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        let values = try? url.resourceValues(forKeys: Set(Self.fileKeys + [.isPackageKey]))
        if values?.isSymbolicLink == true { return [] }
        if isDirectory.boolValue {
            if url.path != realRoot, values?.isPackage == true { return [] }
            return try walk(url)
        }
        guard values?.isRegularFile == true else { return [] }
        return fileRef(url, values).map { [$0] } ?? []
    }

    /// Returns `path` relative to `base` ("" for `base` itself), or nil when it is outside.
    private static func relative(_ path: String, to base: String) -> String? {
        if path == base { return "" }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    /// Returns the folders strictly between `root` and `url`, nearest first.
    private static func ancestors(of url: URL, below root: URL) -> [URL] {
        var out: [URL] = []
        var current = url.deletingLastPathComponent()
        while current.path.count > root.path.count, current.path.hasPrefix(root.path) {
            out.append(current)
            current = current.deletingLastPathComponent()
        }
        return out
    }
}

extension FilesConnector {
    public func load(_ ref: WorkItemRef) async throws -> ItemContent {
        let url = URL(fileURLWithPath: ref.key)
        let ext = url.pathExtension.lowercased()
        let text: String
        if Self.imageExtensions.contains(ext) {
            text = try OCR.recognize(url: url)
        } else if ext == "pdf" {
            guard let doc = PDFDocument(url: url) else { throw ConnectorError.unreadable("not a readable PDF") }
            text = doc.string ?? ""
        } else if ext == "docx" {
            text = try OfficeText.docx(at: url, maxChars: maxTextChars)
        } else if ext == "pptx" {
            text = try OfficeText.pptx(at: url, maxChars: maxTextChars)
        } else if ext == "html" || ext == "htm" {
            text = HTMLText.strip(try Self.readString(url))
        } else {
            text = try Self.readString(url)
        }
        return .text(String(text.prefix(maxTextChars)))
    }

    static func readString(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        // GB18030 covers legacy Chinese text files.
        let gb = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        if let s = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gb))) { return s }
        throw ConnectorError.unreadable("unknown text encoding")
    }
}
