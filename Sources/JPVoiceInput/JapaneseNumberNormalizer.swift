import Foundation

/// Converts standalone Japanese Kanji/Katakana numerals into half-width Arabic digits
/// while protecting proper nouns and idioms (e.g. 二階堂, 二子玉川, 二条, 十分, 百貨店, 十中八九).
enum JapaneseNumberNormalizer {
    private static let digitMap: [Character: Int] = [
        "〇": 0, "零": 0,
        "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
        "六": 6, "七": 7, "八": 8, "九": 9
    ]

    private static let protectedCompounds: [String] = [
        "十分", "十字", "十全", "十中八九", "十人十色", "十把一絡げ",
        "万一", "万全", "万事", "万能", "万歳", "万端", "万病", "万国",
        "百科", "百発百中", "百戦錬磨", "百姓", "百貨店",
        "千差万別", "千載一遇", "千里"
    ]

    private static let counters = "(?:個|本|分|秒|回|番|段階|件|人|円|割|倍|点|行|枚|台|つ|歳|才|年|月|日|時|週間|ヶ月|か月|カ月)"

    private static let compoundRegex = try! NSRegularExpression(
        pattern: "[一二三四五六七八九]?[十百千][一二三四五六七八九十百千〇零]*"
    )
    private static let multiSingleRegex = try! NSRegularExpression(
        pattern: "(?<![\\p{Han}])[〇零一二三四五六七八九]{2,}(?![\\p{Han}])"
    )
    private static let singleWithCounterRegex = try! NSRegularExpression(
        pattern: "(?<![\\p{Han}])([〇零一二三四五六七八九])(?=\(counters))"
    )
    private static let standaloneSingleRegex = try! NSRegularExpression(
        pattern: "(?<![\\p{Han}])([〇零一二三四五六七八九])(?![\\p{Han}])"
    )
    private static let zeroRegex = try! NSRegularExpression(
        pattern: "(?:(?<=^)|(?<=[、。\\s])|(?<=レベル))ゼロ|ゼロ(?=[、。\\s]|とか|から|まで|[やをがにで]|$)"
    )
    private static let decimalRegex = try! NSRegularExpression(
        pattern: "([0-9〇零一二三四五六七八九]+)点([0-9〇零一二三四五六七八九]+)"
    )

    static func normalize(_ input: String) -> String {
        var text = input

        // 1. Compound Kanji numbers containing 十/百/千 (skip any match overlapping a protected idiom)
        text = replaceMatches(in: text, regex: compoundRegex, skipProtected: true) { match in
            guard let val = parseKanjiNumber(match) else { return match }
            return String(val)
        }

        // 2. Sequences of single digits (e.g. 一二三 -> 123)
        text = replaceMatches(in: text, regex: multiSingleRegex, skipProtected: true) { match in
            String(match.compactMap { digitMap[$0].map(String.init) }.joined())
        }

        // 3. Single digit before a counter (Option A: 一個 -> 1個, 五分 -> 5分, 三回 -> 3回)
        text = replaceMatches(in: text, regex: singleWithCounterRegex, skipProtected: true) { match in
            guard let ch = match.first, let d = digitMap[ch] else { return match }
            return String(d)
        }

        // 4. Standalone single digit not adjacent to Kanji (e.g. 三とか二とか -> 3とか2とか, レベル三 -> レベル3)
        text = replaceMatches(in: text, regex: standaloneSingleRegex, skipProtected: true) { match in
            guard let ch = match.first, let d = digitMap[ch] else { return match }
            return String(d)
        }

        // 5. Katakana ゼロ -> 0
        text = replaceMatches(in: text, regex: zeroRegex, skipProtected: false) { _ in "0" }

        // 6. Decimal numbers like `1点五秒` / `一点五` / `0点五` -> `1.5秒` / `1.5` / `0.5`
        text = replaceMatches(in: text, regex: decimalRegex, skipProtected: false) { match in
            let parts = match.split(separator: "点", maxSplits: 1)
            guard parts.count == 2 else { return match }
            let lhs = parts[0].map { digitMap[$0].map(String.init) ?? String($0) }.joined()
            let rhs = parts[1].map { digitMap[$0].map(String.init) ?? String($0) }.joined()
            return "\(lhs).\(rhs)"
        }

        return text
    }

    private static func protectedRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for word in protectedCompounds {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: word, range: searchStart..<text.endIndex)
            {
                ranges.append(found)
                searchStart = found.upperBound
            }
        }
        return ranges
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression,
        skipProtected: Bool,
        transform: (String) -> String
    ) -> String {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return text }

        let protected = skipProtected ? protectedRanges(in: text) : []

        var result = text
        for m in matches.reversed() {
            guard let range = Range(m.range, in: result) else { continue }
            if !protected.isEmpty && protected.contains(where: { $0.overlaps(range) }) {
                continue
            }
            let matched = String(result[range])
            let replacement = transform(matched)
            if replacement != matched {
                result.replaceSubrange(range, with: replacement)
            }
        }
        return result
    }

    private static func parseKanjiNumber(_ str: String) -> Int? {
        var total = 0
        var current = 0
        for ch in str {
            if let d = digitMap[ch] {
                let (mul, overflow1) = current.multipliedReportingOverflow(by: 10)
                let (add, overflow2) = mul.addingReportingOverflow(d)
                guard !overflow1, !overflow2 else { return nil }
                current = add
            } else if ch == "十" || ch == "百" || ch == "千" {
                let unit = (ch == "十") ? 10 : (ch == "百" ? 100 : 1000)
                let factor = (current == 0) ? 1 : current
                let (term, overflow1) = factor.multipliedReportingOverflow(by: unit)
                let (sum, overflow2) = total.addingReportingOverflow(term)
                guard !overflow1, !overflow2 else { return nil }
                total = sum
                current = 0
            } else {
                return nil
            }
        }
        let (finalSum, overflow) = total.addingReportingOverflow(current)
        return overflow ? nil : finalSum
    }
}
