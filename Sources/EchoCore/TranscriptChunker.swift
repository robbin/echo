import Foundation

public enum ChunkSeamKind: Sendable, Equatable {
    case naturalParagraph, sentence, continuation, hardSlice

    var isMidSentence: Bool { self == .continuation || self == .hardSlice }

    func separator(between left: String, and right: String, mode: OutputMode) -> String {
        if isMidSentence {
            guard let last = left.last, let first = right.first else { return "" }
            if mode == .translateToEnglish {
                let endsWord = last.isLetter || last.isNumber || ",;.:!?)]}\"”’%".contains(last)
                let startsWord = first.isLetter || first.isNumber || "([{\"“‘$".contains(first)
                return endsWord && startsWord ? " " : ""
            }
            func isASCIIWord(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber) }
            guard isASCIIWord(first) else { return "" }
            return isASCIIWord(last) || ",;.".contains(last) ? " " : ""
        }

        // Only the two lines touching the seam determine whether a list continues.
        let lastLine = left.split(whereSeparator: \.isNewline).last ?? ""
        let firstLine = right.prefix { !$0.isNewline }
        let listPrefix = #"^\s*(?:[0-9]+(?:[.)]\s+|[、）])|[-*+]\s+|•)"#
        let continuesList = lastLine.range(of: listPrefix, options: .regularExpression) != nil
            && firstLine.range(of: listPrefix, options: .regularExpression) != nil
        return continuesList ? "\n" : "\n\n"
    }
}

public struct TranscriptChunk: Sendable, Equatable {
    public let index: Int
    public let text: String
    public let precedingContext: String?
    public let leadingSeam: ChunkSeamKind?
    public let trailingSeam: ChunkSeamKind?

    public init(
        index: Int, text: String, precedingContext: String?,
        leadingSeam: ChunkSeamKind? = nil, trailingSeam: ChunkSeamKind? = nil
    ) {
        self.index = index
        self.text = text
        self.precedingContext = precedingContext
        self.leadingSeam = leadingSeam
        self.trailingSeam = trailingSeam
    }
}

public enum TranscriptChunker {
    private static let continuationPrefixes: [String] = [
        "因为", "所以", "但是", "但", "而且", "然后", "开始", "并且", "或者", "还有", "以及",
        "就是", "也就是", "也就是说", "是", "而", "不过", "其实", "甚至", "同时", "另外",
        "不对", "说错了", "我改一下", "更正一下", "准确地说", "重新说", "应该改成", "我的意思是",
        "第二", "第三", "第四", "其次", "最后"
    ]

    private static let trailingLeadInSuffixes: [String] = [
        "来说。", "的话。", "就是。", "那个。", "只有。", "包括。"
    ]

    // Keep the original whitespace until all bucket and orphan-tail merges are complete.
    private struct Unit {
        var text: String
        var trailingSeam: ChunkSeamKind?

        mutating func append(_ next: Unit) {
            text += next.text
            trailingSeam = next.trailingSeam
        }
    }

    /// Splits long transcripts into balanced sentence-aligned chunks for concurrent polishing.
    public static func split(
        _ rawText: String,
        thresholdChars: Int = 1800,
        targetChars: Int = 850
    ) -> [TranscriptChunk] {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard thresholdChars > 0, trimmed.count >= thresholdChars else {
            return [TranscriptChunk(index: 0, text: trimmed, precedingContext: nil)]
        }

        let safeTarget = max(200, targetChars)
        let desiredCount = max(2, Int(round(Double(trimmed.count) / Double(safeTarget))))
        let balancedTarget = max(200, (trimmed.count + desiredCount - 1) / desiredCount)
        let softSlackTarget = Int(Double(balancedTarget) * 1.32)

        let units = splitIntoUnits(trimmed, maxUnitChars: Int(Double(balancedTarget) * 1.25))
        guard units.count > 1 else {
            return [TranscriptChunk(index: 0, text: trimmed, precedingContext: nil)]
        }

        var buckets: [Unit] = []
        var current = units[0]
        for unit in units.dropFirst() {
            let projected = current.text.count + unit.text.count
            if projected > balancedTarget {
                let riskySeam = startsWithContinuation(unit.text) || endsWithLeadIn(current.text)
                if !riskySeam || projected > softSlackTarget {
                    buckets.append(current)
                    current = unit
                    continue
                }
            }
            current.append(unit)
        }
        buckets.append(current)

        let minTrailingChars = min(220, max(120, balancedTarget / 3))
        if buckets.count >= 2, let last = buckets.last, last.text.count < minTrailingChars {
            let tail = buckets.removeLast()
            buckets[buckets.count - 1].append(tail)
        }

        return buckets.enumerated().map { idx, bucket in
            let previous = idx > 0 ? buckets[idx - 1] : nil
            return TranscriptChunk(
                index: idx, text: bucket.text.trimmingCharacters(in: .whitespacesAndNewlines),
                precedingContext: previous.map { tailContext(from: $0.text, maxChars: 130) },
                leadingSeam: previous?.trailingSeam, trailingSeam: bucket.trailingSeam
            )
        }
    }

    private static func startsWithContinuation(_ unit: String) -> Bool {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        return continuationPrefixes.contains { trimmed.hasPrefix($0) }
    }

    private static func endsWithLeadIn(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trailingLeadInSuffixes.contains { trimmed.hasSuffix($0) }
    }

    private static func splitIntoUnits(_ text: String, maxUnitChars: Int) -> [Unit] {
        var result: [Unit] = []
        for sentence in splitByDelimiters(Unit(text: text, trailingSeam: nil), weak: false) {
            guard sentence.text.count > maxUnitChars else {
                result.append(sentence)
                continue
            }
            // Prefer weak punctuation before falling back to a bounded word-boundary search.
            for part in splitByDelimiters(sentence, weak: true) {
                var rest = part.text[...]
                while let limit = rest.index(rest.startIndex, offsetBy: maxUnitChars, limitedBy: rest.endIndex),
                      limit < rest.endIndex {
                    var end = limit
                    if !rest[limit].isWhitespace,
                       let space = rest[..<limit].suffix(64).lastIndex(where: \.isWhitespace) {
                        end = space
                    }
                    while end < rest.endIndex && rest[end].isWhitespace { rest.formIndex(after: &end) }
                    guard end < rest.endIndex else { break }
                    result.append(Unit(text: String(rest[..<end]), trailingSeam: .hardSlice))
                    rest = rest[end...]
                }
                result.append(Unit(text: String(rest), trailingSeam: part.trailingSeam))
            }
        }
        return result
    }

    private static func splitByDelimiters(_ unit: Unit, weak: Bool) -> [Unit] {
        let chars = Array(unit.text)
        var parts: [Unit] = []
        var start = 0
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            i += 1
            var seam: ChunkSeamKind
            if weak {
                guard "，；、,;".contains(ch) else { continue }
                seam = .continuation
            } else {
                let asciiEnd = ".!?".contains(ch) && (i == chars.count || chars[i].isWhitespace)
                guard ch.isNewline || "。！？".contains(ch) || asciiEnd else { continue }
                seam = ch.isNewline ? .naturalParagraph : .sentence
            }
            // A newline following a full stop is one paragraph seam, not a separate blank unit.
            while i < chars.count && chars[i].isWhitespace {
                if chars[i].isNewline { seam = .naturalParagraph }
                i += 1
            }
            if i == chars.count { break }
            parts.append(Unit(text: String(chars[start..<i]), trailingSeam: seam))
            start = i
        }
        parts.append(Unit(text: String(chars[start...]), trailingSeam: unit.trailingSeam))
        return parts
    }

    private static func tailContext(from previousChunk: String, maxChars: Int) -> String {
        let clean = previousChunk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count > maxChars else { return clean }
        let suffix = String(clean.suffix(maxChars))
        // Start cleanly after the first sentence/comma boundary if possible
        for sep in ["。", "！", "？", "\n", "，", ", "] {
            if let range = suffix.range(of: sep) {
                let candidate = String(suffix[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.count >= 24 {
                    return candidate
                }
            }
        }
        return suffix
    }
}
