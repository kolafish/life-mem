import UIKit

enum JournalCaptions {
    // Keep complete clauses together. Measure the actual caption area for long text and explicit line breaks.
    static let font = UIFont.systemFont(ofSize: 18)

    static let headingFont = UIFont(name: "STSongti-SC-Bold", size: 29) ?? UIFont.systemFont(ofSize: 29, weight: .semibold)

    static func titles(for text: String) -> [String] {
        split(text, font: headingFont, height: 82, spoken: false)
    }

    static func pages(for text: String, spoken: Bool = false) -> [String] {
        split(text, font: font, height: spoken ? 78 : 122, spoken: spoken)
    }

    private static func split(_ text: String, font: UIFont, height: CGFloat, spoken: Bool) -> [String] {
        var chunks: [String] = [], pending = "", clause = ""
        func fits(_ value: String) -> Bool {
            if spoken && value.count > 34 { return false }
            return (value as NSString).boundingRect(with: CGSize(width: 316, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).height <= height
        }
        func appendClause(sentenceEnd: Bool = false) {
            if !pending.isEmpty && !fits(pending + clause) { chunks.append(pending); pending = "" }
            pending += clause
            clause = ""
            if spoken && sentenceEnd && pending.count >= 7 {
                chunks.append(pending)
                pending = ""
            }
        }
        for character in text {
            let next = String(character)
            if !clause.isEmpty && !fits(clause + next) { appendClause(); chunks.append(pending); pending = "" }
            clause += next
            if "。！？.!?\n".contains(character) { appendClause(sentenceEnd: true) }
            else if "；，、,;".contains(character) { appendClause() }
        }
        appendClause()
        if !pending.isEmpty { chunks.append(pending) }
        return chunks.isEmpty ? [""] : chunks
    }
}
