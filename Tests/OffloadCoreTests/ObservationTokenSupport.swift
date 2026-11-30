import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import OffloadCore

/// One look at the screen as the model receives it: a tool result's text and, for a screenshot, the picture.
struct Observation: Sendable {
    var text: String
    var image: Data?

    init(text: String, image: Data? = nil) { self.text = text; self.image = image }
    init(_ output: ToolOutput) { self.init(text: output.text, image: output.image) }

    /// Pixel size of the attached picture.
    var imageSize: CGSize? { image.flatMap(ObservationTokens.pixelSize) }
}

/// Counts what an observation adds to a model request, in that model's tokens.
protocol TokenCounter: Sendable {
    var name: String { get }
    /// Whether what is counted leaves this Mac.
    var isHosted: Bool { get }
    func count(_ o: Observation) async throws -> Int
}

/// The offline estimate shared by `ObservationTokenTests` and `ObservationTokenLiveTests`: text from its characters,
/// a picture from its size. The live test compares it with exact counts from real models.
enum ObservationTokens {
    static func pixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return CGSize(width: w, height: h)
    }

    /// Claude's price of one image: one token per 28 × 28-pixel patch. Measured on claude-opus-5-5 (2026-11-30, through
    /// the `claude` command, good to about 6 tokens): 200×200 cost 65 (this gives 64), 1000×1000 1301 (1296), 1512×982
    /// 1944 (1944), 1568×1013 2074 (2072). Anthropic's older published price, width × height / 750 capped near 1,600,
    /// does not hold for it: a full screenshot is not capped.
    static func claudeImageTokens(_ size: CGSize) -> Int {
        Int((size.width / 28).rounded(.up) * (size.height / 28).rounded(.up))
    }

    /// ASCII characters per token in the estimate; every other character (CJK, symbols) counts as one token. Measured
    /// on `ui_tree` text from eight windows: 2.26 for claude-opus-5-5, 2.20 for qwen3.5:4b (ids, quotes and positions
    /// are short tokens, so the usual 4 for prose is far off).
    static let charactersPerToken = 2.25

    static func estimatedTextTokens(_ s: String) -> Int {
        var ascii = 0, other = 0
        for u in s.unicodeScalars { if u.isASCII { ascii += 1 } else { other += 1 } }
        return Int((Double(ascii) / charactersPerToken).rounded(.up)) + other
    }

    static func estimate(_ o: Observation) -> Int { estimatedTextTokens(o.text) + (o.imageSize.map(claudeImageTokens) ?? 0) }

    /// A JPEG of `size` with nothing from the screen in it: flat gray, or random noise. Models price a picture by its
    /// size (the live test checks this, gray against noise), so a stand-in costs what the screenshot would, and the
    /// screen's pixels never leave the Mac.
    static func standIn(_ size: CGSize, noise: Bool = false) -> Data {
        let w = Int(size.width), h = Int(size.height)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        if noise, let pixels = ctx.data { arc4random_buf(pixels, ctx.bytesPerRow * h) } else {
            ctx.setFillColor(gray: 0.5, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return data as Data
    }
}

/// `ObservationTokens.estimate`, as a counter.
struct EstimateCounter: TokenCounter {
    var name: String { "estimate" }
    var isHosted: Bool { false }
    func count(_ o: Observation) async throws -> Int { ObservationTokens.estimate(o) }
}

/// Input tokens from the real `claude` command (the user's subscription; no API key). Each count is one request whose
/// reported usage (input + cache write + cache read) is read back, less a baseline request whose message is one
/// character. The command's own preamble varies by a few tokens between requests (measured: 948 to 960 for the same
/// baseline), so the baseline is the median of three and every count is good to about `noise` tokens.
struct ClaudeTokenCounter: TokenCounter {
    let executable: URL
    let model: String?
    let scratch: URL
    let baseline: Int
    /// Spread of the baseline requests.
    let noise: Int
    let name: String
    var isHosted: Bool { true }

    /// Nil unless OFFLOAD_LIVE_CLI=1 and `claude` is logged in. OFFLOAD_TOKEN_MODEL picks the model (default: the CLI's).
    static func make(scratch: URL) async throws -> ClaudeTokenCounter? {
        guard ProcessInfo.processInfo.environment["OFFLOAD_LIVE_CLI"] == "1", let exe = Subprocess.locate("claude") else { return nil }
        guard await ClaudeCLIModel.authStatus(executable: exe).loggedIn else { return nil }
        let model = ProcessInfo.processInfo.environment["OFFLOAD_TOKEN_MODEL"]
        let runs = try await TokenReport.concurrentMap([0, 1, 2], limit: 3) { _ in
            try await inputTokens([["type": "text", "text": "x"]], executable: exe, model: model, scratch: scratch)
        }
        let tokens = runs.map(\.tokens).sorted()
        return ClaudeTokenCounter(executable: exe, model: model, scratch: scratch, baseline: tokens[1], noise: tokens[2] - tokens[0], name: runs[0].model)
    }

    func count(_ o: Observation) async throws -> Int {
        var content: [[String: Any]] = o.image.map { [AnthropicModel.imageBlock($0)] } ?? []
        content.append(["type": "text", "text": o.text.isEmpty ? "x" : o.text])
        return try await Self.inputTokens(content, executable: executable, model: model, scratch: scratch).tokens - baseline
    }

    /// Sends one user message with `content` and returns every input token the request used, and the model's name.
    static func inputTokens(_ content: [[String: Any]], executable: URL, model: String?, scratch: URL) async throws -> (tokens: Int, model: String) {
        let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(0x0A)
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--tools", "",
                    "--no-session-persistence", "--strict-mcp-config", "--setting-sources", "", "--max-turns", "1",
                    "--system-prompt", "Reply with OK only."]
        if let model { args += ["--model", model] }
        var env = ProcessInfo.processInfo.environment
        // As ClaudeCLIModel does: a key in the environment would be billed instead of the subscription.
        for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX"] { env.removeValue(forKey: key) }
        let r = try await Subprocess.run(executable: executable, arguments: args, stdin: line, workingDirectory: scratch, environment: env, timeout: 240)
        let result = r.stdoutText.split(separator: "\n").reversed().lazy
            .compactMap { JSONExtract.firstObject(in: String($0)) }.first { $0["type"] as? String == "result" }
        guard let result, (result["is_error"] as? Bool) != true, let usage = result["usage"] as? [String: Any] else {
            throw LLMError.badResponse("claude gave no usage: \(r.stdoutText.suffix(300)) \(r.stderrText.suffix(300))")
        }
        let tokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].reduce(0) { $0 + (usage[$1] as? Int ?? 0) }
        let name = (result["modelUsage"] as? [String: Any])?.keys.sorted().first ?? model ?? "claude"
        return (tokens, name)
    }
}

/// Exact prompt tokens from a model served by Ollama on this Mac (`prompt_eval_count`), less a baseline request whose
/// message is one character. A random number opens each system prompt so Ollama cannot reuse an earlier request's
/// cache and report fewer tokens.
struct OllamaTokenCounter: TokenCounter {
    let model: String
    let baseline: Int
    var name: String { model }
    var isHosted: Bool { false }

    /// Nil unless OFFLOAD_LIVE_OLLAMA names a model that Ollama serves, such as `qwen3.5:4b`.
    static func make() async throws -> OllamaTokenCounter? {
        guard let model = ProcessInfo.processInfo.environment["OFFLOAD_LIVE_OLLAMA"], !model.isEmpty, model != "1" else { return nil }
        let first = try await promptTokens(model: model, text: "x", image: nil)
        return OllamaTokenCounter(model: model, baseline: first)
    }

    func count(_ o: Observation) async throws -> Int {
        try await Self.promptTokens(model: model, text: o.text.isEmpty ? "x" : o.text, image: o.image) - baseline
    }

    static func promptTokens(model: String, text: String, image: Data?) async throws -> Int {
        var user: [String: Any] = ["role": "user", "content": text]
        if let image { user["images"] = [image.base64EncodedString()] }
        let body: [String: Any] = [
            "model": model, "stream": false, "think": false, "keep_alive": "10m",
            "options": ["num_predict": 1, "temperature": 0],
            "messages": [["role": "system", "content": "Run \(Int.random(in: 1000...9999)). Reply with OK only."], user],
        ]
        var request = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/chat")!, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], let n = obj["prompt_eval_count"] as? Int
        else { throw LLMError.badResponse("ollama: \(String(decoding: data.prefix(300), as: UTF8.self))") }
        return n
    }
}

/// One window, as the three ways of looking at it return it.
struct WindowSample: Sendable {
    var window: String
    /// `ui_tree`'s result: the numbered controls, or a screenshot when the app shows none.
    var tree: Observation
    var controls: Int
    var treeUsable: Bool
    /// Whether the tree lists what the task needs. A window that draws its own buttons beside a few real controls gets
    /// a usable tree that leaves them out, so the agent pays for the tree and then a screenshot.
    var treeIsEnough = true
    /// `screenshot`'s result.
    var screenshot: Observation
    /// `screen_text`'s result: OCR text, what a model without vision gets.
    var ocr: Observation
    /// Whether the window may hold the user's own content (a real app). Its text is then redacted before it is
    /// counted, and its OCR text, which covers the whole display, is counted only on this Mac.
    var personal: Bool
}

struct TokenCounts: Sendable { var tree: Int; var screenshot: Int; var ocr: Int? }

enum TokenReport {
    /// What is sent to count `o`: a stand-in for the picture (same size, no pixels from the screen) and, for a
    /// personal window, the text redacted as `RedactingModel` would redact it, and without the account's name, which
    /// `PIIScan` does not know and window titles carry (Chess: "Game 1 | <full name> - Computer").
    static func outbound(_ o: Observation, personal: Bool) -> Observation {
        Observation(text: personal ? withoutAccountName(PIIScan.redact(o.text).text) : o.text, image: o.imageSize.map { ObservationTokens.standIn($0) })
    }

    static func withoutAccountName(_ text: String) -> String {
        [NSFullUserName(), NSUserName()].filter { $0.count >= 3 }.reduce(text) { $0.replacingOccurrences(of: $1, with: "[name]", options: .caseInsensitive) }
    }

    /// Counts every sample with `counter`, up to `parallel` requests at a time, in sample order.
    static func measure(_ samples: [WindowSample], with counter: TokenCounter, parallel: Int) async throws -> [TokenCounts] {
        enum Kind { case tree, screenshot, ocr }
        var jobs: [(Int, Kind, Observation)] = []
        for (i, s) in samples.enumerated() {
            jobs.append((i, .tree, outbound(s.tree, personal: s.personal)))
            jobs.append((i, .screenshot, outbound(s.screenshot, personal: s.personal)))
            if !(s.personal && counter.isHosted) { jobs.append((i, .ocr, outbound(s.ocr, personal: s.personal))) }
        }
        let counted = try await concurrentMap(jobs.map(\.2), limit: parallel) { try await counter.count($0) }
        var out = samples.map { _ in TokenCounts(tree: 0, screenshot: 0, ocr: nil) }
        for (job, n) in zip(jobs, counted) {
            switch job.1 { case .tree: out[job.0].tree = n; case .screenshot: out[job.0].screenshot = n; case .ocr: out[job.0].ocr = n }
        }
        return out
    }

    static func concurrentMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int, _ f: @escaping @Sendable (T) async throws -> R) async throws -> [R] {
        try await withThrowingTaskGroup(of: (Int, R).self) { group in
            var results = [R?](repeating: nil, count: items.count)
            var next = 0
            while next < min(max(limit, 1), items.count) { let i = next; group.addTask { (i, try await f(items[i])) }; next += 1 }
            while let (i, r) = try await group.next() {
                results[i] = r
                if next < items.count { let j = next; group.addTask { (j, try await f(items[j])) }; next += 1 }
            }
            return results.map { $0! }
        }
    }

    static func percent(saved tree: Int, of shot: Int) -> String {
        shot > 0 ? String(format: "%.0f%%", 100 * (1 - Double(tree) / Double(shot))) : "—"
    }

    static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted(); guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// What looking at `s` costs the agent when it starts with `ui_tree`: the tree, plus a screenshot when the tree
    /// lists controls but not the ones the task needs. (Without controls, `ui_tree` already is a screenshot.)
    static func treePath(_ s: WindowSample, _ c: TokenCounts) -> Int { c.tree + (s.treeUsable && !s.treeIsEnough ? c.screenshot : 0) }

    /// A Markdown table per counter, then a summary over the windows whose tree is enough, and over every window.
    static func render(_ samples: [WindowSample], _ counts: [(name: String, values: [TokenCounts])]) -> String {
        var lines: [String] = []
        for (name, values) in counts {
            lines += ["### \(name)", "", "| window | controls | tree chars | screenshot px | ui_tree | screenshot | screen_text (OCR) | ui_tree saves |",
                      "|---|---:|---:|---|---:|---:|---:|---:|"]
            for (s, c) in zip(samples, values) {
                let px = s.screenshot.imageSize.map { "\(Int($0.width))×\(Int($0.height))" } ?? "—"
                let treeCell = !s.treeUsable ? "\(c.tree) (screenshot fallback)" : s.treeIsEnough ? "\(c.tree)" : "\(c.tree) + screenshot = \(treePath(s, c))"
                lines.append("| \(s.window) | \(s.controls) | \(s.tree.text.count) | \(px) | \(treeCell) | \(c.screenshot) | \(c.ocr.map(String.init) ?? "—") | \(percent(saved: treePath(s, c), of: c.screenshot)) |")
            }
            let pairs = Array(zip(samples, values))
            for (label, group) in [("Windows whose tree is enough", pairs.filter { $0.0.treeUsable && $0.0.treeIsEnough }), ("Every window, as the agent pays", pairs)] where !group.isEmpty {
                let ratios = group.map { 1 - Double(treePath($0.0, $0.1)) / Double(max($0.1.screenshot, 1)) }
                let tree = group.map { treePath($0.0, $0.1) }.reduce(0, +), shot = group.map(\.1.screenshot).reduce(0, +)
                lines += ["", String(format: "%@ (%d): ui_tree %d tokens per look on average against %d for a screenshot; saves %.0f%% in total, %.0f%% at the median (%.0f%% to %.0f%%).",
                                     label, group.count, tree / group.count, shot / group.count, 100 * (1 - Double(tree) / Double(max(shot, 1))),
                                     100 * median(ratios), 100 * (ratios.min() ?? 0), 100 * (ratios.max() ?? 0))]
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}
