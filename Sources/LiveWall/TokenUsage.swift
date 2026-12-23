import Foundation

/// Tokens used, split the way the logs record them.
struct TokenCount: Equatable {
    var input = 0
    var output = 0
    var cacheWrite = 0
    var cacheRead = 0

    var total: Int { input + output + cacheWrite + cacheRead }

    static func + (a: TokenCount, b: TokenCount) -> TokenCount {
        TokenCount(input: a.input + b.input, output: a.output + b.output,
                   cacheWrite: a.cacheWrite + b.cacheWrite, cacheRead: a.cacheRead + b.cacheRead)
    }

    static func += (a: inout TokenCount, b: TokenCount) { a = a + b }

    /// Short form for tight spaces: 950, 12.4K, 3.1M, 1.25B.
    static func compact(_ n: Int) -> String {
        let value = Double(n)
        for (limit, suffix) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where value >= limit {
            let scaled = value / limit
            return (scaled < 10 ? String(format: "%.2f", scaled)
                    : scaled < 100 ? String(format: "%.1f", scaled)
                    : String(format: "%.0f", scaled)) + suffix
        }
        return "\(n)"
    }
}

/// The calendar periods the island totals tokens over.
enum UsagePeriod: CaseIterable, Identifiable {
    case today, week, month, year

    var id: Self { self }

    var label: String {
        switch self {
        case .today: return "Today"
        case .week:  return "Week"
        case .month: return "Month"
        case .year:  return "Year"
        }
    }

    var component: Calendar.Component {
        switch self {
        case .today: return .day
        case .week:  return .weekOfYear
        case .month: return .month
        case .year:  return .year
        }
    }
}

typealias TokenTotals = [LimitTool: [UsagePeriod: TokenCount]]

/// Totals the tokens Claude Code and Codex record on this Mac: the `usage`
/// on each reply in `~/.claude/projects/**/*.jsonl`, and the running
/// `token_count` in `~/.codex/sessions/**/*.jsonl`. Only new lines are read
/// on each pass, so the figures follow along as replies come in.
@MainActor
final class TokenUsageWatcher {
    var onChange: ((TokenTotals) -> Void)?

    private let scanner = TokenLogScanner()
    private let queue = DispatchQueue(label: "com.livewall.tokens", qos: .utility)
    private var timer: Timer?
    private var scanning = false
    private var last: TokenTotals = [:]

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        let scanner = scanner
        queue.async { scanner.reset() }
        last = [:]
        onChange?([:])
    }

    func refresh() {
        guard !scanning else { return }
        scanning = true
        let scanner = scanner
        queue.async { [weak self] in
            let totals = scanner.scan()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scanning = false
                    guard self.timer != nil, totals != self.last else { return }
                    self.last = totals
                    self.onChange?(totals)
                }
            }
        }
    }
}

/// Reads the logs off the main thread. Only ever used from the watcher's
/// serial queue.
final class TokenLogScanner: @unchecked Sendable {
    private let claudeRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
    /// `LIVEWALL_CODEX_SESSIONS` overrides the location (used for testing).
    private let codexRoot = ProcessInfo.processInfo.environment["LIVEWALL_CODEX_SESSIONS"].map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex/sessions")

    /// Tokens per tool per local day, for this calendar year.
    private var days: [LimitTool: [Date: TokenCount]] = [:]
    /// How far into each log has been read.
    private var offsets: [URL: UInt64] = [:]
    /// Claude Code writes one line per content block of a reply, each with
    /// the same usage, so replies are counted once by message and request.
    private var seenReplies = Set<String>()
    /// Codex logs a running total per session; this is the last one seen.
    private var codexRunning: [URL: TokenCount] = [:]
    private var year: Int?

    private let calendar = Calendar.current
    private let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let whole = ISO8601DateFormatter()

    func reset() {
        days = [:]
        offsets = [:]
        seenReplies = []
        codexRunning = [:]
        year = nil
    }

    func scan() -> TokenTotals {
        let now = Date()
        let thisYear = calendar.component(.year, from: now)
        if year != thisYear { reset(); year = thisYear }
        let yearStart = calendar.dateInterval(of: .year, for: now)?.start ?? now

        for file in logs(under: claudeRoot, since: yearStart) { read(file, tool: .claude) }
        for file in logs(under: codexRoot, since: yearStart) { read(file, tool: .chatGPT) }

        var totals: TokenTotals = [:]
        for (tool, perDay) in days {
            var periods: [UsagePeriod: TokenCount] = [:]
            for period in UsagePeriod.allCases {
                guard let start = calendar.dateInterval(of: period.component, for: now)?.start else { continue }
                periods[period] = perDay.filter { $0.key >= start }.values.reduce(TokenCount(), +)
            }
            if (periods[.year]?.total ?? 0) > 0 { totals[tool] = periods }
        }
        return totals
    }

    // MARK: Files

    private func logs(under root: URL, since start: Date) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var files: [URL] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified >= start { files.append(url) }
        }
        return files
    }

    /// Reads whole lines added since the last pass, a chunk at a time.
    private func read(_ file: URL, tool: LimitTool) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var offset = offsets[file] ?? 0
        if size < offset { offset = 0; codexRunning[file] = nil }   // rewritten
        guard size > offset else { return }
        try? handle.seek(toOffset: offset)

        var carry = Data()
        while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            carry.append(chunk)
            guard let lastNewline = carry.lastIndex(of: UInt8(ascii: "\n")) else { continue }
            let complete = carry[carry.startIndex...lastNewline]
            for line in complete.split(separator: UInt8(ascii: "\n")) {
                switch tool {
                case .claude:  claudeLine(line)
                case .chatGPT: codexLine(line, file: file)
                }
            }
            offset += UInt64(complete.count)
            carry = Data(carry[carry.index(after: lastNewline)...])
        }
        offsets[file] = offset
    }

    private static let usageKey = Data("\"usage\"".utf8)
    private static let tokenCountKey = Data("\"token_count\"".utf8)

    private func claudeLine(_ line: Data) {
        guard line.range(of: Self.usageKey) != nil,
              let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              json["type"] as? String == "assistant",
              let message = json["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let day = day(json["timestamp"]) else { return }
        if let id = message["id"] as? String {
            let key = id + ":" + (json["requestId"] as? String ?? "")
            guard seenReplies.insert(key).inserted else { return }
        }
        let count = TokenCount(input: int(usage["input_tokens"]), output: int(usage["output_tokens"]),
                               cacheWrite: int(usage["cache_creation_input_tokens"]),
                               cacheRead: int(usage["cache_read_input_tokens"]))
        days[.claude, default: [:]][day, default: TokenCount()] += count
    }

    private func codexLine(_ line: Data, file: URL) {
        guard line.range(of: Self.tokenCountKey) != nil,
              let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = json["payload"] as? [String: Any],
              payload["type"] as? String == "token_count",
              let info = payload["info"] as? [String: Any],
              let usage = info["total_token_usage"] as? [String: Any] else { return }
        // Codex's input includes the cached part; split it out.
        let cached = int(usage["cached_input_tokens"])
        let running = TokenCount(input: max(int(usage["input_tokens"]) - cached, 0),
                                 output: int(usage["output_tokens"]),
                                 cacheWrite: int(usage["cache_write_input_tokens"]),
                                 cacheRead: cached)
        let previous = codexRunning[file] ?? TokenCount()
        codexRunning[file] = running
        let added = TokenCount(input: max(running.input - previous.input, 0),
                               output: max(running.output - previous.output, 0),
                               cacheWrite: max(running.cacheWrite - previous.cacheWrite, 0),
                               cacheRead: max(running.cacheRead - previous.cacheRead, 0))
        guard added.total > 0, let day = day(json["timestamp"]) else { return }
        days[.chatGPT, default: [:]][day, default: TokenCount()] += added
    }

    private func day(_ value: Any?) -> Date? {
        guard let text = value as? String,
              let date = fractional.date(from: text) ?? whole.date(from: text),
              calendar.component(.year, from: date) == year else { return nil }
        return calendar.startOfDay(for: date)
    }

    private func int(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }
}
