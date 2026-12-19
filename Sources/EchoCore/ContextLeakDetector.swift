import Foundation

/// Compare only literal fragments of this chunk's original prompt. Never return matched text.
package struct ContextLeakDetector {
    private let references: [NormalizedText]
    private let hasTrailingSeam: Bool
    private let sourceRuns: Set<ArraySlice<Character>>
    private static let minimumLength = 24
    private static let runLength = 6

    package init(chunk: TranscriptChunk, recentHistory: String?) {
        // PromptBuilder uses one or the other. RecentHistoryContext flattens each entry to one line.
        let preceding = chunk.precedingContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = preceding.isEmpty
            ? (recentHistory ?? "").split(whereSeparator: \.isNewline).map(String.init)
            : [preceding]
        references = parts.map(NormalizedText.init).filter { $0.characters.count >= Self.minimumLength }
        hasTrailingSeam = chunk.trailingSeam != nil
        guard !references.isEmpty else {
            sourceRuns = []
            return
        }
        let source = Self.fold(chunk.text).filter { $0.isLetter || $0.isNumber }
        sourceRuns = Set(Self.runs(Array(source)))
    }

    private static func fold(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }

    private static func runs(_ characters: [Character]) -> [ArraySlice<Character>] {
        characters.indices.dropLast(runLength - 1).map { characters[$0..<($0 + runLength)] }
    }

    package func detectsLeak(in output: String) -> Bool {
        guard !references.isEmpty else { return false }
        let text = NormalizedText(output)
        guard text.characters.count >= Self.minimumLength else { return false }
        for reference in references {
            for start in text.starts where text.characters.count - start >= Self.minimumLength {
                if unsupported(text, from: start, in: reference) { return true }
            }
            if hasTrailingSeam, unsupported(text, from: 0, in: reference, atEnd: true) { return true }
        }
        return false
    }

    private func unsupported(_ output: NormalizedText, from start: Int, in reference: NormalizedText,
                             atEnd: Bool = false) -> Bool {
        let range = reference.longestMatch(output.characters[start...], atEnd: atEnd)
        guard range.count >= Self.minimumLength else { return false }
        let offset = atEnd ? output.characters.count - range.count : start
        guard !reference.isIdentifier(range), !output.isIdentifier(offset..<(offset + range.count)) else { return false }
        let fragment = reference.characters[range]
        guard !fragment.allSatisfy(\.isNumber) else { return false }
        let han = fragment.filter { $0.unicodeScalars.first?.properties.isIdeographic == true }.count
        let minimumGap: Int
        if han >= 12 {
            minimumGap = 16
        } else {
            guard range.count >= 40, reference.words.filter({ range.contains($0) }).count >= 6,
                  fragment.filter({ $0.isASCII && $0.isLetter }).count * 2 >= range.count else { return false }
            minimumGap = 24
        }

        // Union exact runs supported by this chunk, not by the whole transcript. Full
        // repeats cover every position; small corrections leave only short gaps.
        var covered = 0, end = 0, longestGap = 0
        for (start, run) in Self.runs(Array(fragment)).enumerated() where sourceRuns.contains(run) {
            longestGap = max(longestGap, start - end)
            covered += start + Self.runLength - max(start, end)
            end = start + Self.runLength
        }
        longestGap = max(longestGap, range.count - end)
        return covered * 10 < range.count * 7 && longestGap >= minimumGap
    }

    private struct NormalizedText {
        var characters: [Character] = []
        var starts: [Int] = []
        var words: [Range<Int>] = []
        private var identifiers: [Range<Int>] = []

        init(_ text: String) {
            for line in fold(text).split(whereSeparator: \.isNewline) {
                let first = line.drop(while: \.isWhitespace)
                guard !first.isEmpty else { continue }
                starts.append(characters.count)
                // Also check after an optional numbered list marker at the start of a line.
                let digits = first.prefix(while: \.isNumber)
                if !digits.isEmpty, let marker = first.dropFirst(digits.count).first, ".、)".contains(marker) {
                    starts.append(characters.count + digits.count)
                }
                // Preserve word and code-token boundaries before removing punctuation.
                for token in first.split(whereSeparator: { $0.isWhitespace || "，。！？；,;!?".contains($0) }) {
                    let start = characters.count
                    characters.append(contentsOf: token.filter { $0.isLetter || $0.isNumber })
                    let range = start..<characters.count
                    if !token.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
                       token.contains(where: { "/\\_".contains($0) }) || token.contains("::") {
                        identifiers.append(range)
                    } else if token.contains(where: { $0.isASCII && $0.isLetter }) {
                        words.append(range)
                    }
                }
            }
        }

        func isIdentifier(_ range: Range<Int>) -> Bool {
            identifiers.contains { $0.contains(range) }
        }

        // Only extend a match from an output boundary. Prefer the maximal fragment
        // so a short substring cannot overrule support for a longer real repetition.
        func longestMatch(_ output: ArraySlice<Character>, atEnd: Bool) -> Range<Int> {
            var best = 0..<0
            for offset in characters.indices {
                let limit = min(characters.count - offset, output.count)
                if limit <= best.count { break }
                var length = 0
                while length < limit {
                    let i = atEnd ? characters.count - 1 - offset - length : offset + length
                    let j = atEnd ? output.endIndex - 1 - length : output.startIndex + length
                    guard characters[i] == output[j] else { break }
                    length += 1
                }
                if length > best.count {
                    let start = atEnd ? characters.count - offset - length : offset
                    best = start..<(start + length)
                }
            }
            return best
        }
    }
}
