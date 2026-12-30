import AppKit
enum MarkdownPreview {
    nonisolated static func inlinePlain(_ text: String) -> String {
        guard let parsed = try? AttributedString(markdown: text, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)) else { return text }
        return String(parsed.characters)
    }
}
