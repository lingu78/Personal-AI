import Foundation
import SwiftSoup

/// Converts an HTML page to compact Markdown for the model.
///
/// Scripts, styles, forms and navigation are dropped. Elements hidden from human readers
/// (`hidden`, `aria-hidden`, `display:none`, `visibility:hidden`, zero font size) are dropped
/// too: hidden text is a common carrier for prompt injection.
public enum HTMLToMarkdown {
    public struct Page: Sendable, Hashable {
        public var title: String
        public var markdown: String
        public var links: Int
    }

    public static func convert(_ html: String, baseURL: URL?) -> Page {
        do {
            let document = try SwiftSoup.parse(html, baseURL?.absoluteString ?? "")
            let title = (try? document.title()) ?? ""
            try document.select(
                "script, style, noscript, template, svg, canvas, iframe, object, embed, form, button, input, select, textarea, nav, footer, aside, [hidden], [aria-hidden=true], [role=navigation], [role=banner], [role=contentinfo]"
            ).remove()
            for element in try document.select("[style]").array() {
                let style = (try? element.attr("style"))?.lowercased().replacingOccurrences(of: " ", with: "") ?? ""
                if style.contains("display:none") || style.contains("visibility:hidden") || style.contains("font-size:0")
                    || style.contains("opacity:0;") || style.hasSuffix("opacity:0")
                {
                    try element.remove()
                }
            }
            let root =
                try document.select("article").first() ?? document.select("main, [role=main]").first() ?? document.body()
            guard let root else { return Page(title: title, markdown: "", links: 0) }
            var renderer = Renderer()
            renderer.render(root)
            return Page(title: title, markdown: renderer.finish(), links: renderer.linkCount)
        } catch {
            // Fall back to crude tag stripping rather than failing the tool.
            return Page(title: "", markdown: stripTags(html), links: 0)
        }
    }

    /// Removes tags and decodes the most common entities. Used for snippets and as a fallback.
    public static func stripTags(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&#x27;": "'", "&nbsp;": " "]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        return text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Renderer {
        private var output = ""
        private var listStack: [(ordered: Bool, index: Int)] = []
        private var inPre = false
        private(set) var linkCount = 0

        mutating func finish() -> String {
            // Collapse runs of blank lines and trailing spaces.
            let lines = output.components(separatedBy: "\n").map { line -> String in
                var line = line
                while line.hasSuffix(" ") { line.removeLast() }
                return line
            }
            var result: [String] = []
            var blank = 0
            for line in lines {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    blank += 1
                    if blank > 1 { continue }
                    result.append("")
                } else {
                    blank = 0
                    result.append(line)
                }
            }
            return result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private mutating func ensureBlankLine() {
            if output.isEmpty { return }
            if output.hasSuffix("\n\n") { return }
            output += output.hasSuffix("\n") ? "\n" : "\n\n"
        }

        private mutating func ensureNewline() {
            if output.isEmpty || output.hasSuffix("\n") { return }
            output += "\n"
        }

        private mutating func appendText(_ text: String) {
            if inPre {
                output += text
                return
            }
            var collapsed = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            if output.isEmpty || output.hasSuffix("\n") || output.hasSuffix(" ") {
                while collapsed.hasPrefix(" ") { collapsed.removeFirst() }
            }
            output += collapsed
        }

        mutating func render(_ node: Node) {
            if let text = node as? TextNode {
                appendText(text.getWholeText())
                return
            }
            guard let element = node as? Element else { return }
            let tag = element.tagName().lowercased()
            switch tag {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                ensureBlankLine()
                let level = Int(tag.dropFirst()) ?? 2
                output += String(repeating: "#", count: level) + " "
                renderChildren(element)
                ensureBlankLine()
            case "p", "div", "section", "header", "figure", "figcaption", "dl", "details", "summary":
                ensureBlankLine()
                renderChildren(element)
                ensureBlankLine()
            case "br":
                output += "\n"
            case "hr":
                ensureBlankLine()
                output += "---"
                ensureBlankLine()
            case "ul", "ol":
                ensureNewline()
                listStack.append((ordered: tag == "ol", index: 0))
                renderChildren(element)
                listStack.removeLast()
                ensureBlankLine()
            case "li":
                ensureNewline()
                let depth = max(listStack.count - 1, 0)
                var marker = "-"
                if var top = listStack.last, top.ordered {
                    top.index += 1
                    listStack[listStack.count - 1] = top
                    marker = "\(top.index)."
                }
                output += String(repeating: "  ", count: depth) + marker + " "
                renderChildren(element)
                ensureNewline()
            case "dt":
                ensureNewline()
                output += "**"
                renderChildren(element)
                output += "**"
                ensureNewline()
            case "dd":
                ensureNewline()
                output += ": "
                renderChildren(element)
                ensureNewline()
            case "pre":
                ensureBlankLine()
                let language = ((try? element.select("code").first()?.className()) ?? "")
                    .components(separatedBy: " ").first { $0.hasPrefix("language-") }?
                    .replacingOccurrences(of: "language-", with: "") ?? ""
                output += "```\(language)\n"
                inPre = true
                output += (try? element.text(trimAndNormaliseWhitespace: false)) ?? ""
                inPre = false
                ensureNewline()
                output += "```"
                ensureBlankLine()
            case "code", "kbd", "samp":
                if inPre {
                    renderChildren(element)
                } else {
                    let text = (try? element.text()) ?? ""
                    output += "`\(text)`"
                }
            case "strong", "b":
                wrap(element, "**")
            case "em", "i":
                wrap(element, "*")
            case "a":
                let href = (try? element.absUrl("href")) ?? ""
                let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { return }
                if href.hasPrefix("http://") || href.hasPrefix("https://") {
                    linkCount += 1
                    output += "[\(text)](\(href))"
                } else {
                    appendText(text)
                }
            case "img":
                let alt = ((try? element.attr("alt")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !alt.isEmpty { output += "[image: \(alt)]" }
            case "blockquote":
                ensureBlankLine()
                var inner = Renderer()
                inner.renderChildren(element)
                let quoted = inner.finish().components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
                output += quoted
                ensureBlankLine()
            case "table":
                ensureBlankLine()
                output += renderTable(element)
                ensureBlankLine()
            default:
                renderChildren(element)
            }
        }

        mutating func renderChildren(_ element: Element) {
            for child in element.getChildNodes() { render(child) }
        }

        private mutating func wrap(_ element: Element, _ marker: String) {
            let text = ((try? element.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if !(output.isEmpty || output.hasSuffix(" ") || output.hasSuffix("\n") || output.hasSuffix("(")) { output += " " }
            output += marker + text + marker
        }

        private func renderTable(_ table: Element) -> String {
            guard let rows = try? table.select("tr").array(), !rows.isEmpty else { return "" }
            var lines: [String] = []
            for (index, row) in rows.prefix(200).enumerated() {
                let cells = ((try? row.select("th, td").array()) ?? []).map { cell -> String in
                    ((try? cell.text()) ?? "").replacingOccurrences(of: "|", with: "\\|")
                }
                guard !cells.isEmpty else { continue }
                lines.append("| " + cells.joined(separator: " | ") + " |")
                if index == 0 { lines.append("|" + String(repeating: " --- |", count: cells.count)) }
            }
            return lines.joined(separator: "\n")
        }
    }
}
