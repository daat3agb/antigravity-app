import Foundation

struct QuotaRingItem: Identifiable, Equatable {
    let id: String
    let familyName: String     // e.g. "Gemini", "Claude & GPT"
    let windowName: String     // e.g. "5 小时", "每周"
    let isFiveHour: Bool
    let isWeekly: Bool
    let remainingPercent: Int  // 0...100
    let resetRaw: String       // e.g. "2026-12-21 22:43 CST"

    var fraction: Double {
        max(0.0, min(1.0, Double(remainingPercent) / 100.0))
    }

    var shortResetText: String {
        let trimmed = resetRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "满额待用" }
        // Format "2026-12-21 22:43 CST" -> "今日 22:43 重置" or "12-21 22:43"
        let pattern = #"(\d{4})-(\d{2})-(\d{2})\s+(\d{2}:\d{2})"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           m.numberOfRanges == 5,
           let rY = Range(m.range(at: 1), in: trimmed),
           let rM = Range(m.range(at: 2), in: trimmed),
           let rD = Range(m.range(at: 3), in: trimmed),
           let rT = Range(m.range(at: 4), in: trimmed) {
            let datePart = "\(trimmed[rY])-\(trimmed[rM])-\(trimmed[rD])"
            let timePart = String(trimmed[rT])
            let todayFmt = DateFormatter()
            todayFmt.dateFormat = "yyyy-MM-dd"
            if datePart == todayFmt.string(from: Date()) {
                return "\(timePart) 重置"
            }
            return "\(trimmed[rM])-\(trimmed[rD]) \(timePart)"
        }
        return trimmed
    }
}

struct QuotaUsageSnapshot: Equatable {
    let items: [QuotaRingItem]
    let rawFallbackLines: [String]
    let fetchedAt: Date
    let errorMessage: String?

    var geminiFiveHour: QuotaRingItem? {
        items.first(where: { $0.familyName.lowercased().contains("gemini") && $0.isFiveHour })
    }

    var geminiWeekly: QuotaRingItem? {
        items.first(where: { $0.familyName.lowercased().contains("gemini") && $0.isWeekly })
    }

    var primaryMenuSummary: String? {
        if let fh = geminiFiveHour, let wk = geminiWeekly {
            return "Gemini 5h \(fh.remainingPercent)% · 周 \(wk.remainingPercent)%"
        }
        if let first = items.first {
            return "\(first.familyName) \(first.windowName) \(first.remainingPercent)%"
        }
        return nil
    }
}

/// Fetches and parses account model quota from `<managedAgy> usage`.
final class QuotaUsageService {
    static let shared = QuotaUsageService()

    private init() {}

    func fetchUsage(binaryURL: URL) async -> QuotaUsageSnapshot {
        let now = Date()
        let out = await SubprocessRunner.run(
            executable: binaryURL.path,
            arguments: ["usage"],
            timeoutSeconds: 20
        )

        let combined = out.stdout.isEmpty ? out.stderr : out.stdout
        guard out.exitCode == 0 || combined.contains("%") else {
            let errText = out.combined.isEmpty ? "退出码 \(out.exitCode)" : out.combined
            return QuotaUsageSnapshot(
                items: [],
                rawFallbackLines: [],
                fetchedAt: now,
                errorMessage: "获取额度失败：\(errText)"
            )
        }

        let (items, fallbackLines) = parseUsageOutput(combined)
        return QuotaUsageSnapshot(
            items: items,
            rawFallbackLines: fallbackLines,
            fetchedAt: now,
            errorMessage: items.isEmpty && fallbackLines.isEmpty ? "暂无可展示的额度数据" : nil
        )
    }

    private func parseUsageOutput(_ raw: String) -> ([QuotaRingItem], [String]) {
        var parsed: [QuotaRingItem] = []
        var fallback: [String] = []

        let ansiRegex = try? NSRegularExpression(pattern: #"\u{001B}\[[0-9;]*[A-Za-z]"#)
        let pctRegex = try? NSRegularExpression(pattern: #"(\d{1,3})%"#)

        for rawLine in raw.components(separatedBy: .newlines) {
            // Strip terminal carriage-return spinner frames (keep content after last \r)
            let afterCR = rawLine.components(separatedBy: "\r").last ?? rawLine
            let stripped: String
            if let ar = ansiRegex {
                stripped = ar.stringByReplacingMatches(
                    in: afterCR,
                    range: NSRange(afterCR.startIndex..., in: afterCR),
                    withTemplate: ""
                )
            } else {
                stripped = afterCR
            }
            let line = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            if lower == "quota:" || lower.contains("fetching usage") { continue }

            if let pr = pctRegex,
               let match = pr.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let numRange = Range(match.range(at: 1), in: line),
               let fullRange = Range(match.range, in: line),
               let pct = Int(line[numRange]) {

                let beforePct = String(line[..<fullRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let afterPct = String(line[fullRange.upperBound...]).trimmingCharacters(in: .whitespaces)

                let (family, windowLabel, isFiveHour, isWeekly) = classifyQuotaLabel(beforePct)
                let id = "\(family)-\(windowLabel)-\(parsed.count)"
                parsed.append(QuotaRingItem(
                    id: id,
                    familyName: family,
                    windowName: windowLabel,
                    isFiveHour: isFiveHour,
                    isWeekly: isWeekly,
                    remainingPercent: max(0, min(100, pct)),
                    resetRaw: afterPct
                ))
            } else {
                fallback.append(line)
            }
        }

        // Sort neatly: Gemini first (5h -> Weekly), then Claude & GPT (5h -> Weekly), then others
        let sorted = parsed.sorted { a, b in
            let rankA = sortRank(a)
            let rankB = sortRank(b)
            if rankA != rankB { return rankA < rankB }
            return a.id < b.id
        }

        return (sorted, fallback)
    }

    private func classifyQuotaLabel(_ text: String) -> (family: String, window: String, isFiveHour: Bool, isWeekly: Bool) {
        let lower = text.lowercased()

        let family: String
        if lower.contains("gemini") {
            family = "Gemini"
        } else if lower.contains("claude") || lower.contains("gpt") {
            family = "Claude & GPT"
        } else {
            // Split by 2+ spaces if present
            let parts = text.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            family = parts.first ?? text
        }

        let isFiveHour = lower.contains("five hour") || lower.contains("5 hour") || lower.contains("5h")
        let isWeekly = lower.contains("weekly") || lower.contains("week")

        let window: String
        if isFiveHour {
            window = "5 小时"
        } else if isWeekly {
            window = "每周"
        } else {
            let parts = text.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            window = parts.count > 1 ? parts[1] : "剩余"
        }

        return (family, window, isFiveHour, isWeekly)
    }

    private func sortRank(_ item: QuotaRingItem) -> Int {
        let famRank: Int
        if item.familyName == "Gemini" {
            famRank = 0
        } else if item.familyName == "Claude & GPT" {
            famRank = 10
        } else {
            famRank = 20
        }
        let winRank = item.isFiveHour ? 0 : (item.isWeekly ? 1 : 2)
        return famRank + winRank
    }
}
