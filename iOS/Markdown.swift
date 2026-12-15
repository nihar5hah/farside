import SwiftUI

/// An Aside reply as native blocks: headings, lists, quotes, code, rules and GFM tables, like Aside on the Mac.
struct MarkdownBlocks: View {
    let text: String

    var body: some View {
        BlockStack(blocks: Self.blocks(for: text)).textSelection(.enabled)
    }
}

extension MarkdownBlocks {
    enum Block: Equatable {
        case heading(level: Int, text: AttributedString)
        case paragraph(AttributedString)
        case list([Item])
        case quote([Block])
        case code(language: String, code: String)
        case rule
        case table(header: [AttributedString], alignments: [TextAlignment], rows: [[AttributedString]])
    }

    struct Item: Equatable {
        enum Marker: Equatable { case bullet, number(Int), task(done: Bool) }
        var marker: Marker
        var text: AttributedString
        var children: [Item] = []
    }

    private final class Parsed {
        let blocks: [Block]
        init(_ blocks: [Block]) { self.blocks = blocks }
    }

    private static let cache: NSCache<NSString, Parsed> = {
        let cache = NSCache<NSString, Parsed>()
        cache.countLimit = 400
        return cache
    }()

    /// `parse(_:)`, cached per text: a chat redraws its replies far more often than they change.
    static func blocks(for text: String) -> [Block] {
        if let hit = cache.object(forKey: text as NSString) { return hit.blocks }
        let blocks = parse(text)
        cache.setObject(Parsed(blocks), forKey: text as NSString)
        return blocks
    }

    /// Splits Markdown into blocks. Anything it doesn't recognise stays a plain paragraph.
    static func parse(_ text: String) -> [Block] {
        parse(text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init), depth: 0)
    }

    /// Inline Markdown (bold, italic, code, links) inside one block.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        var result = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        // The reply's ink colour would hide links; show them in the accent colour, as Aside does.
        for run in result.runs where run.link != nil { result[run.range].foregroundColor = Color.activity }
        return result
    }

    private enum Start {
        case fence(marker: String, language: String, indent: Int)
        case heading(Int, String)
        case rule, quote, list
        case table([String], [TextAlignment])
    }

    private struct Draft {
        var marker: Item.Marker
        var lines: [String]
        var children: [Draft] = []
        var item: Item { Item(marker: marker, text: MarkdownBlocks.inline(lines.joined(separator: "\n")), children: children.map(\.item)) }
    }

    private static func trimmed(_ line: String) -> String { line.trimmingCharacters(in: .whitespaces) }

    private static func parse(_ lines: [String], depth: Int) -> [Block] {
        var blocks: [Block] = [], paragraph: [String] = [], i = 0
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(inline(paragraph.joined(separator: "\n")))) }
            paragraph = []
        }
        while i < lines.count {
            let t = trimmed(lines[i])
            if t.isEmpty { flush(); i += 1; continue }
            guard let kind = start(lines, i, depth: depth) else { paragraph.append(t); i += 1; continue }
            flush()
            switch kind {
            case .heading(let level, let text):
                blocks.append(.heading(level: level, text: inline(text))); i += 1
            case .rule:
                blocks.append(.rule); i += 1
            case .fence(let marker, let language, let indent):
                // An unclosed fence runs to the end, so a streaming reply shows its code as it arrives.
                var code: [String] = []
                i += 1
                while i < lines.count {
                    let line = lines[i], t = trimmed(line)
                    i += 1
                    if t.hasPrefix(marker), t.allSatisfy({ $0 == marker.first }) { break }
                    code.append(String(line.dropFirst(min(indent, line.prefix(while: { $0 == " " }).count))))
                }
                blocks.append(.code(language: language, code: code.joined(separator: "\n")))
            case .quote:
                var inner: [String] = []
                while i < lines.count {
                    let t = trimmed(lines[i])
                    if t.hasPrefix(">") {
                        let rest = t.dropFirst()
                        inner.append(String(rest.first == " " ? rest.dropFirst() : rest)); i += 1
                    } else if !t.isEmpty, let last = inner.last, !trimmed(last).isEmpty, start(lines, i, depth: depth) == nil {
                        inner.append(t); i += 1 // lazy continuation
                    } else { break }
                }
                blocks.append(.quote(parse(inner, depth: depth + 1)))
            case .list:
                blocks.append(list(lines, &i, depth: depth))
            case .table(let header, let alignments):
                i += 2
                var rows: [[String]] = []
                while i < lines.count, lines[i].contains("|"), !trimmed(lines[i]).isEmpty { rows.append(cells(lines[i])); i += 1 }
                func cell(_ text: String) -> AttributedString {
                    inline(text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive]))
                }
                blocks.append(.table(header: header.map(cell), alignments: alignments,
                                     rows: rows.map { row in header.indices.map { $0 < row.count ? cell(row[$0]) : AttributedString() } }))
            }
        }
        flush()
        return blocks
    }

    private static func start(_ lines: [String], _ i: Int, depth: Int) -> Start? {
        let line = lines[i], t = trimmed(line)
        guard let first = t.first else { return nil }
        if first == "`" || first == "~" {
            let marker = String(t.prefix(while: { $0 == first }))
            let info = trimmed(String(t.dropFirst(marker.count)))
            if marker.count >= 3, first == "~" || !info.contains("`") {
                return .fence(marker: marker, language: info.split(separator: " ").first.map(String.init) ?? "",
                              indent: line.prefix(while: { $0 == " " }).count)
            }
        }
        if first == "#" {
            let level = t.prefix(while: { $0 == "#" }).count
            let rest = t.dropFirst(level)
            if level <= 6, rest.isEmpty || rest.first == " " || rest.first == "\t" {
                var text = trimmed(String(rest))
                if let closing = text.range(of: #"(^|[ \t])#+$"#, options: .regularExpression) { text.removeSubrange(closing) }
                return .heading(level, trimmed(text))
            }
        }
        if "-*_".contains(first), t.range(of: #"^([-*_])([ \t]*\1){2,}$"#, options: .regularExpression) != nil { return .rule }
        if first == ">", depth < 4 { return .quote }
        if listItem(line) != nil { return .list }
        if line.contains("|"), i + 1 < lines.count, lines[i + 1].contains("|") {
            let header = cells(line), delimiters = cells(lines[i + 1])
            if delimiters.count == header.count,
               delimiters.allSatisfy({ $0.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }) {
                return .table(header, delimiters.map { $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .trailing) : .leading })
            }
        }
        return nil
    }

    private static func cells(_ line: String) -> [String] {
        var row = trimmed(line)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|"), !row.hasSuffix("\\|") { row.removeLast() }
        var cells = [""], escaped = false
        for c in row {
            if c == "|", !escaped { cells.append("") } else { cells[cells.count - 1].append(c) }
            escaped = c == "\\" && !escaped
        }
        return cells.map(trimmed)
    }

    private static func listItem(_ line: String) -> (indent: Int, marker: Item.Marker, text: String)? {
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        let indent = line[..<body.startIndex].reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let digits = body.prefix(while: { ("0"..."9").contains($0) })
        var marker = Item.Marker.bullet, rest: Substring
        if let c = body.first, "-*+".contains(c) {
            rest = body.dropFirst()
        } else if (1...9).contains(digits.count), let n = Int(digits), let d = body.dropFirst(digits.count).first, d == "." || d == ")" {
            marker = .number(n); rest = body.dropFirst(digits.count + 1)
        } else { return nil }
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = trimmed(String(rest))
        let box = text.prefix(3)
        if box == "[ ]" || box == "[x]" || box == "[X]", text.count == 3 || text.dropFirst(3).first == " " {
            marker = .task(done: box != "[ ]"); text = trimmed(String(text.dropFirst(3)))
        }
        return (indent, marker, text)
    }

    /// One list with at most one nested level; deeper items join the nested level.
    private static func list(_ lines: [String], _ i: inout Int, depth: Int) -> Block {
        var items: [Draft] = []
        let base = listItem(lines[i])?.indent ?? 0
        var childIndent = Int.max
        func draft(_ found: (indent: Int, marker: Item.Marker, text: String), after siblings: [Draft]) -> Draft {
            // Numbers count on from the first item, as CommonMark does ("1. 1. 1." reads 1, 2, 3).
            if case .number = found.marker, case .number(let previous)? = siblings.last?.marker {
                return Draft(marker: .number(previous + 1), lines: [found.text])
            }
            return Draft(marker: found.marker, lines: [found.text])
        }
        func append(_ lines: [String], toChild: Bool) {
            let last = items.count - 1
            if toChild, !items[last].children.isEmpty {
                items[last].children[items[last].children.count - 1].lines += lines
            } else {
                items[last].lines += lines
            }
        }
        while i < lines.count {
            let t = trimmed(lines[i])
            if t.isEmpty {
                var next = i + 1
                while next < lines.count, trimmed(lines[next]).isEmpty { next += 1 }
                i = next
                guard next < lines.count, !items.isEmpty else { break }
                let kind = start(lines, next, depth: depth)
                if case .list? = kind { continue } // a loose list: the next item follows a blank line
                let indent = lines[next].prefix(while: { $0 == " " || $0 == "\t" }).count
                guard kind == nil, indent >= base + 2 else { break }
                append(["", trimmed(lines[next])], toChild: indent - childIndent >= 2)
                i += 1
                continue
            }
            let kind = start(lines, i, depth: depth)
            if case .list? = kind, let found = listItem(lines[i]) {
                if found.indent >= base + 2, !items.isEmpty {
                    items[items.count - 1].children.append(draft(found, after: items[items.count - 1].children))
                    childIndent = min(childIndent, found.indent)
                } else {
                    items.append(draft(found, after: items))
                    childIndent = .max
                }
                i += 1
                continue
            }
            guard kind == nil, !items.isEmpty else { break } // a heading, fence, rule, quote or table ends the list
            append([t], toChild: true) // continuation of the last item, indented or lazy
            i += 1
        }
        return .list(items.map(\.item))
    }
}

private struct BlockStack: View {
    let blocks: [MarkdownBlocks.Block]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { BlockView(block: blocks[$0]) }
        }
    }
}

private struct BlockView: View {
    let block: MarkdownBlocks.Block

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(text)
                .font(level == 1 ? Font.title2.bold() : level == 2 ? Font.title3.bold() : Font.headline)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            Text(text)
        case .list(let items):
            ListBlock(items: items)
        case .quote(let blocks):
            BlockStack(blocks: blocks)
                .foregroundStyle(.secondary)
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color.ink.opacity(0.18)).frame(width: 3)
                }
        case .code(let language, let code):
            CodeBlock(language: language, code: code)
        case .rule:
            Divider().padding(.vertical, 4).accessibilityHidden(true)
        case .table(let header, let alignments, let rows):
            TableBlock(header: header, alignments: alignments, rows: rows)
        }
    }
}

private struct ListBlock: View {
    let items: [MarkdownBlocks.Item]
    var nested = false
    @ScaledMetric(relativeTo: .body) private var markerWidth: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    marker(item.marker).frame(minWidth: markerWidth, alignment: .trailing)
                    Text(item.text)
                }
                .accessibilityElement(children: .combine)
                if !item.children.isEmpty {
                    ListBlock(items: item.children, nested: true).padding(.leading, markerWidth + 6)
                }
            }
        }
    }

    @ViewBuilder private func marker(_ marker: MarkdownBlocks.Item.Marker) -> some View {
        switch marker {
        case .bullet:
            Text(verbatim: nested ? "◦" : "•").accessibilityHidden(true)
        case .number(let n):
            Text(verbatim: "\(n).").monospacedDigit()
        case .task(let done):
            Text(Image(systemName: done ? "checkmark.square.fill" : "square"))
                .foregroundStyle(done ? Color.activity : .secondary)
                .accessibilityLabel(done ? "Done" : "Not done")
        }
    }
}

private struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language.isEmpty ? "code" : language)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .accessibilityLabel(language.isEmpty ? "Code" : "\(language) code")
                Spacer()
                Button {
                    UIPasteboard.copyLocally(code)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(copied ? Color.activity : .secondary)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Code copied" : "Copy code")
                .sensoryFeedback(.success, trigger: copied) { _, now in now }
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.2))
                    if !Task.isCancelled { copied = false }
                }
            }
            .padding(.leading, 12).padding(.trailing, 4)
            ScrollView(.horizontal) {
                Text(verbatim: code)
                    .font(.callout.monospaced())
                    .padding(.horizontal, 12).padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .background(Color.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct TableBlock: View {
    let header: [AttributedString]
    let alignments: [TextAlignment]
    let rows: [[AttributedString]]
    @ScaledMetric(relativeTo: .subheadline) private var maxCellWidth: CGFloat = 220

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    ForEach(header.indices, id: \.self) { column in
                        cell(header[column], column).bold()
                            .gridColumnAlignment(alignments[column] == .center ? .center : alignments[column] == .trailing ? .trailing : .leading)
                    }
                }
                ForEach(rows.indices, id: \.self) { row in
                    Divider()
                    GridRow {
                        ForEach(header.indices, id: \.self) { column in
                            let name = String(header[column].characters), value = String(rows[row][column].characters)
                            cell(rows[row][column], column).accessibilityLabel(name.isEmpty ? value : "\(name): \(value)")
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .font(.subheadline)
    }

    private func cell(_ text: AttributedString, _ column: Int) -> some View {
        CellWidth(max: maxCellWidth) { Text(text).multilineTextAlignment(alignments[column]) }
    }
}

/// A table cell as wide as its text, up to `max`, where long text wraps. A plain `.frame(maxWidth:)`
/// truncates instead, because the table's horizontal scroll view proposes no width.
private struct CellWidth: Layout {
    let max: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let cell = subviews.first else { return .zero }
        return cell.sizeThatFits(.init(width: min(cell.sizeThatFits(.unspecified).width, max), height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

#if DEBUG
extension MarkdownBlocks {
    /// Assertion check of the block parser. Call it from a debug build or a `swiftc` harness.
    static func selfTest() {
        func plain(_ text: AttributedString) -> String { String(text.characters) }

        guard case .heading(2, let title)? = parse("## Plan **today** ##").first else { return assertionFailure("heading") }
        assert(plain(title) == "Plan today")

        let lists = parse("- one\n  - [x] done\n    - deep\n  more\n- [ ] two\n\n3. three\n3. four")
        guard lists.count == 1, case .list(let items) = lists[0] else { return assertionFailure("nested list") }
        assert(items.map(\.marker) == [.bullet, .task(done: false), .number(3), .number(4)])
        assert(items[0].children.map(\.marker) == [.task(done: true), .bullet])
        assert(plain(items[0].children[1].text) == "deep\nmore")

        let tables = parse("Totals:\n| Name | Qty | Note |\n|:-----|----:|:---:|\n| a | 1 | x \\| y |\n| b |")
        guard tables.count == 2, case .table(let header, let alignments, let rows) = tables[1] else { return assertionFailure("table") }
        assert(header.map(plain) == ["Name", "Qty", "Note"])
        assert(alignments == [.leading, .trailing, .center])
        assert(rows.map { $0.map(plain) } == [["a", "1", "x | y"], ["b", "", ""]])

        let fence = parse("Run:\n   ```swift\n   let x = 1\n     indented")
        guard fence.count == 2, case .code("swift", let code) = fence[1] else { return assertionFailure("unterminated fence") }
        assert(code == "let x = 1\n  indented")

        guard case .paragraph(let cited)? = parse("See [the docs](https://example.com/a) for it. [1](https://example.com/b?x=1)").first
        else { return assertionFailure("links") }
        assert(cited.runs.compactMap { $0.link?.absoluteString } == ["https://example.com/a", "https://example.com/b?x=1"])
        assert(plain(cited) == "See the docs for it. 1")

        assert(parse("* * *") == [.rule])
        assert(parse("> quoted\nlazy") == [.quote([.paragraph(inline("quoted\nlazy"))])])
        for text in ["**Bold** lead", "####### seven", "| a |\n|---|---|", "``` inline ``` code", "1.5x faster"] {
            guard case .paragraph? = parse(text).first else { return assertionFailure("paragraph: \(text)") }
        }
        for junk in ["", "```", "~~~~", "|", "- ", "#", "1.", "\r\n\r\n", "> - a\n> ```\n> b", String(repeating: ">", count: 5000)] {
            _ = parse(junk)
        }
    }
}
#endif
