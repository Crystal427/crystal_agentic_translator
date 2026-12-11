import Foundation
import NaturalLanguage

struct AlignedSentencePlan {
    struct Sentence: Encodable {
        let id: Int
        let source: String
    }

    struct Response: Codable {
        struct Entry: Codable, Sendable {
            let id: Int
            let translation: String
        }

        let sentences: [Entry]
    }

    let sentences: [Sentence]
    private let separators: [String]
    private let trailingWhitespace: String

    init(source: String, language: String) {
        let tokenizer = NLTokenizer(unit: .sentence)
        switch language.lowercased() {
        case "日语", "日文", "japanese", "ja", "ja-jp": tokenizer.setLanguage(.japanese)
        case "英语", "英文", "english", "en": tokenizer.setLanguage(.english)
        default: break
        }

        var sentences: [Sentence] = []
        var separators: [String] = []
        var pendingWhitespace = ""

        func add(_ segment: Substring, joinsPrevious: Bool = false) {
            guard let first = segment.firstIndex(where: { !$0.isWhitespace }),
                  let last = segment.lastIndex(where: { !$0.isWhitespace }) else {
                pendingWhitespace += segment
                return
            }
            let end = segment.index(after: last)
            let gap = pendingWhitespace + segment[..<first]
            if joinsPrevious, let previous = sentences.last {
                sentences[sentences.count - 1] = Sentence(id: previous.id, source: previous.source + gap + segment[first..<end])
            } else {
                separators.append(gap)
                sentences.append(Sentence(id: sentences.count + 1, source: String(segment[first..<end])))
            }
            pendingWhitespace = String(segment[end...])
        }

        var previousLineEnd = source.startIndex
        var previousLineContinues = false
        source.enumerateSubstrings(in: source.startIndex..<source.endIndex, options: [.byLines, .substringNotRequired]) {
            _, range, _, _ in
            pendingWhitespace += source[previousLineEnd..<range.lowerBound]
            let line = String(source[range])
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSectionMarker = TextChunker.isSectionHeading(trimmed) || TextChunker.isSectionDivider(trimmed)
            // A single break in an unfinished line may be a TXT wrap. Keep visible paragraph, speech and list markers.
            let joinsPrevious = previousLineContinues && !isSectionMarker
                && pendingWhitespace.filter(\.isNewline).count == 1
                && line.first.map { !$0.isWhitespace && !"「『“\"‘（(—―–-・•●◦○▪‣*＊".contains($0) } == true
                && !line.hasPrefix("+ ")
            tokenizer.string = line
            var cursor = line.startIndex
            for token in tokenizer.tokens(for: line.startIndex..<line.endIndex) {
                add(line[cursor..<token.upperBound], joinsPrevious: joinsPrevious && cursor == line.startIndex)
                cursor = token.upperBound
            }
            add(line[cursor...], joinsPrevious: joinsPrevious && cursor == line.startIndex)
            previousLineContinues = !isSectionMarker && trimmed.last.map { !"。！？!?．.」』”’\"…".contains($0) } == true
            previousLineEnd = range.upperBound
        }
        pendingWhitespace += source[previousLineEnd...]
        self.sentences = sentences
        self.separators = separators
        self.trailingWhitespace = pendingWhitespace
    }

    func batches(maxCharacters: Int?) -> [[Sentence]] {
        guard let maxCharacters else { return [sentences] }
        var batches: [[Sentence]] = []
        var batch: [Sentence] = []
        var characters = 0
        for sentence in sentences {
            if !batch.isEmpty, characters + sentence.source.count > maxCharacters {
                batches.append(batch)
                batch = []
                characters = 0
            }
            batch.append(sentence)
            characters += sentence.source.count
        }
        if !batch.isEmpty { batches.append(batch) }
        return batches
    }

    static func validationError(for response: Response, expected: [Sentence]) -> String? {
        guard let first = expected.first, let last = expected.last else { return "没有可翻译的原句。" }
        var seen: Set<Int> = []
        for entry in response.sentences {
            guard (first.id...last.id).contains(entry.id) else { return "句子编号 \(entry.id) 不在本次输入中。" }
            guard seen.insert(entry.id).inserted else { return "句子编号 \(entry.id) 重复。" }
            let text = entry.translation.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.contains(where: \.isNewline) else {
                return "句子编号 \(entry.id) 须提供一条非空译文，句内不能换行。"
            }
        }
        let missing = expected.lazy.map(\.id).filter { !seen.contains($0) }.prefix(8)
        return missing.isEmpty ? nil : "缺少句子编号 \(missing.map(String.init).joined(separator: "、"))。"
    }

    // Called after validating that each source ID has exactly one translated entry.
    func assemble(_ response: Response) -> (text: String, pairs: [SentenceTranslationPair]) {
        let sorted = response.sentences.sorted { $0.id < $1.id }
        let pairs = zip(sentences, sorted).map { sentence, entry in
            SentenceTranslationPair(source: sentence.source, translation: entry.translation.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let text = zip(separators, pairs).map { $0 + $1.translation }.joined() + trailingWhitespace
        return (text, pairs)
    }
}

struct BatchTranslationCheckpoint: Codable, Sendable {
    let digest: String
    let entries: [AlignedSentencePlan.Response.Entry]
}

struct SentenceTranslationPair: Codable, Equatable, Sendable {
    let source: String
    let translation: String
}

extension AlignedSentencePlan.Response {
    func batchStructureError(expectedIDs: Set<Int>) -> String? {
        var seen: Set<Int> = []
        for entry in sentences {
            guard expectedIDs.contains(entry.id) else { return "句子编号 \(entry.id) 不在本批输入中。" }
            guard seen.insert(entry.id).inserted else { return "句子编号 \(entry.id) 重复。" }
        }
        return nil
    }

    var usableBatchEntries: [Entry] {
        sentences.filter {
            let text = $0.translation.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty && !text.contains(where: \.isNewline)
        }
    }
}
