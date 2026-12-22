import Foundation

enum FillerRemovalLevel: Int, CaseIterable, Sendable {
    case none = 0
    case light = 1
    case standard = 2
    case strong = 3

    var displayName: String {
        switch self {
        case .none:
            return "レベル 0: なし"
        case .light:
            return "レベル 1: 弱（言い淀みのみ）"
        case .standard:
            return "レベル 2: 標準"
        case .strong:
            return "レベル 3: 強（書き言葉）"
        }
    }
}

enum JapaneseFillerFilter {
    private struct CompiledRule {
        let regex: NSRegularExpression
        let replacement: String

        init(_ pattern: String, _ replacement: String) {
            self.regex = try! NSRegularExpression(pattern: pattern)
            self.replacement = replacement
        }
    }

    // Pure hesitation fillers (Level 1)
    private static let hesitationFillers = "(?:えっと|ええ|うんと|え)"
    private static let hesitationEndFillers = "(?:えっと|ええ|うんと)"

    // Fixed verbal bridges (Level 2)
    private static let standardFillers = "(?:なんていうんですかね|あれですねえ?|なんだろう|えっと|ええ|うんと|え)"
    private static let standardEndFillers = "(?:なんていうんですかね|あれですねえ?|なんだろう|えっと|ええ|うんと)"

    // Standalone colloquial fillers with punctuation (Level 3)
    private static let strongColloquialFillers = "(?:あの|その|まあ|なんか|なんだ)"
    private static let allStrongFillers = "(?:\(standardFillers)|\(strongColloquialFillers))"

    // Matches dotted/spaced uppercase acronyms like "G. P. T.", "G.P.T.", "A. P. T."
    private static let dottedAcronymRegex = try! NSRegularExpression(
        pattern: "(?<![A-Za-z])([A-Z]\\.[ \\t]*[A-Z](?:\\.[ \\t]*[A-Z])*\\.?)(?![A-Za-z])"
    )

    // Always-on cleanup (runs even at Level 0): removes stray ASCII spaces around Japanese characters
    private static let alwaysCleanupRules: [CompiledRule] = [
        CompiledRule("(?<=[\\p{Hiragana}\\p{Katakana}\\p{Han}、。])[ \\t]+(?=[\\p{Hiragana}\\p{Katakana}\\p{Han}、。])", ""),
        CompiledRule("(?<=[\\p{Hiragana}\\p{Katakana}\\p{Han}])[ \\t]+(?=[A-Za-z0-9])", ""),
        CompiledRule("(?<=[A-Za-z0-9])[ \\t]+(?=[\\p{Hiragana}\\p{Katakana}\\p{Han}])", ""),
        CompiledRule("(?<=[、。])[ \\t]+", ""),
        CompiledRule("[ \\t]{2,}", " ")
    ]

    private static let punctuationCleanupRules: [CompiledRule] = [
        CompiledRule("、{2,}", "、"),
        CompiledRule("。、+", "。"),
        CompiledRule("、+。", "。"),
        CompiledRule("^[、。\\s]+", ""),
        CompiledRule("、$", "")
    ]

    private static let lightRules: [CompiledRule] = [
        CompiledRule("(?:^|(?<=[、。\\s]))\(hesitationFillers)(?:[、。]+|\\s+)", ""),
        // Catch `それではえ、` / `必要なえ、` / `にてえ、` where `え` attaches right after a particle/ending
        CompiledRule("(?<=[はがをにでとからもてのな])え[、。\\s]+", ""),
        CompiledRule("(?:^|(?<=[、。\\s]))\(hesitationEndFillers)$", "")
    ] + punctuationCleanupRules

    private static let standardRules: [CompiledRule] = [
        CompiledRule("(?<=[をがのにへで])、\(standardFillers)[、。]+\\s*", ""),
        CompiledRule("(?<=[をがのにへで])、\(standardFillers)\\s+", ""),
        CompiledRule("(?<=[はがをにでとからもてのな])え[、。\\s]+", ""),
        CompiledRule("(?:^|(?<=[、。\\s]))\(standardFillers)(?:[、。]+|\\s+)", ""),
        CompiledRule("(?:^|(?<=[、。\\s]))\(standardEndFillers)$", "")
    ] + punctuationCleanupRules

    private static let strongRules: [CompiledRule] = [
        CompiledRule("(?<=[をがのにへで])、\(allStrongFillers)[、。]+\\s*", ""),
        CompiledRule("(?<=[をがのにへで])、\(standardFillers)\\s+", ""),
        CompiledRule("(?<=[はがをにでとからもてのな])え[、。\\s]+", ""),
        CompiledRule("(?:^|(?<=[、。\\s]))\(standardFillers)(?:[、。]+|\\s+)", ""),
        CompiledRule("(?:^|(?<=[、。\\s]))\(strongColloquialFillers)[、。]+\\s*", ""),
        CompiledRule("(?:^|(?<=[、。\\s]))\(standardEndFillers)$", "")
    ] + punctuationCleanupRules

    static func clean(_ input: String, level: FillerRemovalLevel = .strong) -> String {
        var text = input

        // Apply filler rules for Level 1..3
        let activeRules: [CompiledRule]
        switch level {
        case .none:
            activeRules = []
        case .light:
            activeRules = lightRules
        case .standard:
            activeRules = standardRules
        case .strong:
            activeRules = strongRules
        }

        for rule in activeRules {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = rule.regex.stringByReplacingMatches(in: text, range: range, withTemplate: rule.replacement)
        }

        // Collapse dotted/spaced acronyms like "G. P. T." -> "GPT", "A. P. T." -> "APT"
        text = collapseDottedAcronyms(text)

        // Always strip stray spaces between Japanese characters (even at Level 0)
        for rule in alwaysCleanupRules {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = rule.regex.stringByReplacingMatches(in: text, range: range, withTemplate: rule.replacement)
        }

        if level == .standard || level == .strong {
            text = JapaneseNumberNormalizer.normalize(text)
        }

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapseDottedAcronyms(_ input: String) -> String {
        let ns = input as NSString
        let matches = dottedAcronymRegex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        let result = NSMutableString(string: input)
        for match in matches.reversed() {
            let matched = ns.substring(with: match.range)
            let collapsed = matched.filter { $0.isLetter }
            result.replaceCharacters(in: match.range, with: collapsed)
        }
        return result as String
    }
}
