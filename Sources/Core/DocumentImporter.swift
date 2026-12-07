import CryptoKit
import Darwin
import Foundation
import SwiftSoup
import ZIPFoundation
import cmark_gfm
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum DocumentImporter {
    static let extensions = ["txt", "text", "epub", "pdf", "docx", "doc", "odt", "rtf", "html", "htm", "xhtml", "md", "markdown", "fb2"]
    private static let partLimit: UInt64 = 64 * 1024 * 1024

    static func read(_ url: URL, progress: @escaping (String) -> Void = { _ in }) async throws -> Book {
        let kind = url.pathExtension.lowercased()
        let title = url.deletingPathExtension().lastPathComponent
        guard extensions.contains(kind) else { throw ParoluError("Nesubtenata dokumentformato.") }
        try Task.checkCancellation()
        var book: Book
        switch kind {
        case "epub": book = try epub(url, title: title)
        case "docx", "odt": book = try office(url, kind: kind, title: title)
        case "pdf": book = try PDFImport.read(url, title: title, progress: progress)
        default:
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size >= 0, UInt64(size) <= partLimit else { throw ParoluError("La dokumento estas tro granda.") }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            switch kind {
            case "rtf":
                book = try RTFImport.read(data, title: title)
            case "doc":
                book = try BinaryWord.read(data, title: title)
            case "fb2":
                let xml = try XMLPart.parse(data)
                let meta = xml.first("title-info")
                let author = meta?.descendants("author").map { author in
                    ["first-name", "middle-name", "last-name"].compactMap { author.first($0)?.text.trimmed }.joined(separator: " ")
                }.joined(separator: " ") ?? ""
                var blocks = [(String, Int)]()
                func collect(_ node: XMLPart, level: Int, heading: Bool) {
                    let depth = node.name == "section" ? level + 1 : level
                    if node.name == "p" {
                        blocks.append((node.text, heading ? max(1, depth) : 0))
                    } else {
                        for child in node.children { collect(child, level: depth, heading: heading || node.name == "title") }
                    }
                }
                for body in xml.descendants("body") { collect(body, level: 0, heading: false) }
                book = makeBook(title: meta?.first("book-title")?.text.trimmed.nonEmpty ?? title, author: author, blocks: blocks)
            case "html", "htm", "xhtml":
                let parsed = try html(decode(data), title: title)
                book = parsed.book
            case "md", "markdown":
                let markdown = decode(data)
                // Preserve inline HTML for the text-only importer, which never renders or follows links.
                guard let markup = cmark_markdown_to_html(markdown, markdown.utf8.count, CMARK_OPT_UNSAFE) else {
                    throw ParoluError("Ne eblas legi la Markdown-dokumenton.")
                }
                defer { free(markup) }
                book = try html(String(cString: markup), title: title).book
            default:
                book = Book(title: title, chapters: [Chapter(title: title, paragraphs: decode(data).lineNormalized.components(separatedBy: "\n\n"))])
            }
        }
        try Task.checkCancellation()
        guard book.chapters.contains(where: { !$0.text.trimmed.isEmpty }) else { throw ParoluError("La dokumento ne enhavas legeblan tekston.") }
        book.format = kind
        book.sourceName = url.lastPathComponent
        book.sourceHash = try FileDigest.sha256(url)
        return book
    }

    static func decode(_ data: Data) -> String {
        if data.starts(with: [0xef, 0xbb, 0xbf]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xff, 0xfe]), let text = String(data: Data(data.dropFirst(2)), encoding: .utf16LittleEndian) { return text }
        if data.starts(with: [0xfe, 0xff]), let text = String(data: Data(data.dropFirst(2)), encoding: .utf16BigEndian) { return text }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    static func makeBook(title: String, author: String = "", blocks: [(String, Int)]) -> Book {
        var chapters = [Chapter(title: title)]
        for (raw, level) in blocks {
            let text = clean(raw)
            guard !text.isEmpty else { continue }
            if level > 0 {
                if chapters[chapters.count - 1].paragraphs.isEmpty {
                    chapters[chapters.count - 1].title = text
                    chapters[chapters.count - 1].level = level
                } else { chapters.append(Chapter(title: text, level: level)) }
            }
            chapters[chapters.count - 1].paragraphs.append(text)
        }
        return Book(title: title, author: author, chapters: chapters)
    }

    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{0007}", with: " ").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmed
    }

    private static func entry(_ path: String, from archive: Archive) throws -> Data? {
        guard let item = archive[path], item.type == .file else { return nil }
        guard item.uncompressedSize <= partLimit else { throw ParoluError("Parto de la dokumento estas tro granda.") }
        var result = Data()
        let checksum = try archive.extract(item) { chunk in
            try Task.checkCancellation()
            guard UInt64(result.count) + UInt64(chunk.count) <= partLimit else { throw ParoluError("Parto de la dokumento estas tro granda.") }
            result.append(chunk)
        }
        guard checksum == item.checksum, result.count == item.uncompressedSize else { throw ParoluError("Parto de la dokumento estas difektita.") }
        return result
    }

    private static func xml(_ path: String, from archive: Archive) throws -> XMLPart? {
        try entry(path, from: archive).map(XMLPart.parse)
    }

    private static func office(_ url: URL, kind: String, title: String) throws -> Book {
        let archive = try Archive(url: url, accessMode: .read)
        let path = kind == "docx" ? "word/document.xml" : "content.xml"
        guard let doc = try xml(path, from: archive) else { throw ParoluError("Mankas la enhavo de la dokumento.") }
        let meta = try xml(kind == "docx" ? "docProps/core.xml" : "meta.xml", from: archive)
        let title = meta?.first("title")?.text.trimmed.nonEmpty ?? title
        let author = meta?.first("creator")?.text.trimmed ?? ""
        if kind == "odt" {
            return makeBook(title: title, author: author, blocks: doc.descendants("p", "h", stopAtMatch: true).map {
                let text = $0.text { element in
                    // The reading representation collapses repeated whitespace.
                    ["s", "tab", "line-break"].contains(element.name) ? " " : nil
                }
                return (text, $0.name == "h" ? Int($0.attributes["outline-level"] ?? "") ?? 1 : 0)
            })
        }
        let styles = try xml("word/styles.xml", from: archive)
        var levels = [String: Int]()
        for style in styles?.descendants("style") ?? [] {
            guard let id = style.attributes["styleId"] else { continue }
            let direct = style.first("outlineLvl")?.attributes["val"].flatMap(Int.init)
            let heading = id.range(of: #"^heading[1-9]$"#, options: [.caseInsensitive, .regularExpression]) != nil
            let level = direct.map { $0 + 1 } ?? (heading ? id.last?.wholeNumberValue ?? 0 : 0)
            if (1...9).contains(level) { levels[id.lowercased()] = level }
        }
        return makeBook(title: title, author: author, blocks: doc.descendants("p", wordAlternates: true).map { p in
            let properties = p.children.first { $0.name == "pPr" }
            let direct = properties?.first("outlineLvl")?.attributes["val"].flatMap(Int.init)
            let style = properties?.first("pStyle")?.attributes["val"]?.lowercased() ?? ""
            let level = direct.map { (0...8).contains($0) ? $0 + 1 : 0 } ?? levels[style, default: 0]
            let runs = p.descendants("t", "tab", "br", excluding: ["p", "pPr", "rPr"], wordAlternates: true)
            let text = runs.map { $0.name == "t" ? $0.text : " " }.joined()
            return (text, level)
        })
    }

    private static func html(_ markup: String, title: String, spine: Bool = false, boundaries: [String: String] = [:]) throws -> (book: Book, anchors: [String: (Int, Int)]) {
        let doc = try SwiftSoup.parse(markup)
        try doc.select("script,style,form,button,svg,noscript").remove()
        if !spine {
            for element in try doc.select("nav,header,footer,aside").array() {
                let type = try element.attr("epub:type")
                let role = try element.attr("role")
                if type.isEmpty && !role.lowercased().split(separator: " ").contains(where: { $0.hasPrefix("doc-") }) {
                    try element.remove()
                }
            }
        }
        let displayTitle = try doc.title().trimmed.nonEmpty ?? title
        let author = try doc.select("meta[name=author]").first()?.attr("content") ?? ""
        var chapters = [Chapter(title: displayTitle)]
        var anchors = [String: (Int, Int)]()
        var length = 0
        var looseText = ""
        let blocks: Set<String> = ["p", "div", "section", "article", "main", "nav", "header", "footer", "aside",
                                   "li", "pre", "blockquote", "td", "th", "br", "hr"]
        let notes: Set<String> = ["footnote", "footnotes", "endnote", "endnotes", "doc-footnote", "doc-footnotes", "doc-endnote", "doc-endnotes"]
        func flush() {
            let text = clean(looseText)
            if !text.isEmpty {
                chapters[chapters.count - 1].paragraphs.append(text)
                length += text.utf16.count + 2
            }
            looseText = ""
        }
        func anchor(_ node: Element) throws {
            let id = try node.attr("id").nonEmpty ?? node.attr("name").nonEmpty
            if let id {
                let prefix = clean(looseText)
                let space = !prefix.isEmpty && looseText.last?.isWhitespace == true ? 1 : 0
                anchors[id] = (chapters.count - 1, length + prefix.utf16.count + space)
            }
        }
        func walk(_ node: Node, inNote: Bool, headingText: Bool = false, depth: Int = 0) throws {
            guard depth < 256 else { throw ParoluError("La HTML-strukturo estas tro profunda.") }
            try Task.checkCancellation()
            if let text = node as? TextNode { looseText += text.getWholeText(); return }
            guard let element = node as? Element else { return }
            let tag = element.tagName().lowercased()
            let level = tag.count == 2 && tag.first == "h" ? tag.last?.wholeNumberValue ?? 0 : 0
            let type = try element.attr("epub:type") + " " + element.attr("role")
            let isNote = type.split(whereSeparator: \.isWhitespace).contains { notes.contains(String($0)) }
            let insideNote = inNote || isNote
            let id = try element.attr("id")
            let namedBoundary = headingText ? nil : boundaries[id]
            if let namedBoundary {
                flush()
                if chapters[chapters.count - 1].paragraphs.isEmpty {
                    chapters[chapters.count - 1].title = namedBoundary
                } else {
                    chapters.append(Chapter(title: namedBoundary))
                    length = 0
                }
            }
            if (1...6).contains(level), !headingText {
                flush()
                let heading = clean(try element.text())
                guard !heading.isEmpty else { return }
                if !insideNote || namedBoundary != nil {
                    if chapters[chapters.count - 1].paragraphs.isEmpty {
                        chapters[chapters.count - 1].title = namedBoundary ?? heading
                        chapters[chapters.count - 1].level = level
                    } else {
                        chapters.append(Chapter(title: heading, level: level))
                        length = 0
                    }
                }
                try anchor(element)
                for child in element.getChildNodes() { try walk(child, inNote: insideNote, headingText: true, depth: depth + 1) }
                looseText = heading
                flush()
                return
            }
            let separate = !headingText && (blocks.contains(tag) || (isNote && !inNote))
            if separate { flush() }
            try anchor(element)
            for child in element.getChildNodes() { try walk(child, inNote: insideNote, headingText: headingText, depth: depth + 1) }
            if separate { flush() }
        }
        if let body = doc.body() { try walk(body, inNote: false) }
        flush()
        for (key, position) in anchors {
            anchors[key] = (position.0, min(position.1, chapters[position.0].text.utf16.count))
        }
        return (Book(title: displayTitle, author: author, chapters: chapters), anchors)
    }

    private static func relative(_ href: String, to path: String) -> String? {
        let value = href.removingPercentEncoding ?? href
        guard !value.contains("\\"),
              let base = URL(string: "https://epub.invalid/" + path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!),
              let target = URL(string: value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value, relativeTo: base)?.absoluteURL,
              target.host == "epub.invalid" else { return nil }
        return String(target.path.dropFirst())
    }

    private static func epub(_ url: URL, title: String) throws -> Book {
        let archive = try Archive(url: url, accessMode: .read)
        guard let root = try xml("META-INF/container.xml", from: archive)?.first("rootfile")?.attributes["full-path"],
              let package = try xml(root, from: archive) else { throw ParoluError("Mankas la EPUB-katalogo.") }
        let meta = package.first("metadata")
        let title = meta?.first("title")?.text.trimmed.nonEmpty ?? title
        var book = Book(title: title, author: meta?.first("creator")?.text.trimmed ?? "", description: meta?.first("description")?.text.trimmed ?? "")
        let manifest = package.first("manifest")?.children.filter { $0.name == "item" } ?? []
        var items = [String: XMLPart]()
        for item in manifest { if let id = item.attributes["id"] { items[id] = item } }
        let coverID = meta?.descendants("meta").first { $0.attributes["name"] == "cover" }?.attributes["content"]
        let coverItem = manifest.first { $0.attributes["properties"]?.split(separator: " ").contains("cover-image") == true } ?? coverID.flatMap { items[$0] }
        if let href = coverItem?.attributes["href"], let path = relative(href, to: root) { book.cover = try entry(path, from: archive) }

        guard let spine = package.first("spine") else { throw ParoluError("Mankas la EPUB-legordo.") }
        struct Navigation {
            let title: String
            let target: String?
            let children: [Navigation]
        }
        func target(_ href: String, relativeTo base: String) -> String? {
            let pieces = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = pieces.first else { return nil }
            let path = first.isEmpty ? base : relative(String(first), to: base)
            let anchor = pieces.count == 2 ? "#" + (String(pieces[1]).removingPercentEncoding ?? String(pieces[1])) : ""
            return path.map { $0 + anchor }
        }
        var navigation = [Navigation]()
        let nav = manifest.first { $0.attributes["properties"]?.split(separator: " ").contains("nav") == true }
        if let href = nav?.attributes["href"], let path = relative(href, to: root), let data = try entry(path, from: archive) {
            let doc = try SwiftSoup.parse(decode(data))
            let navs = try doc.select("nav").array()
            let toc = try navs.first {
                try $0.attr("epub:type").split(separator: " ").contains("toc") || $0.attr("role") == "doc-toc"
            } ?? navs.first
            func entries(_ list: Element?, depth: Int = 0) throws -> [Navigation] {
                guard let list, depth < 128 else { return [] }
                return try list.children().array().filter { $0.tagName() == "li" }.compactMap { item in
                    let children = item.children().array()
                    let nested = try entries(children.first { $0.tagName() == "ol" }, depth: depth + 1)
                    guard let label = children.first(where: { $0.tagName() == "a" || $0.tagName() == "span" }) else { return nil }
                    return Navigation(title: try label.text(), target: target(try label.attr("href"), relativeTo: path), children: nested)
                }
            }
            navigation = try entries(toc?.select("ol").first())
            if navigation.isEmpty, let toc {
                navigation = try toc.select("a[href]").array().map {
                    Navigation(title: try $0.text(), target: target(try $0.attr("href"), relativeTo: path), children: [])
                }
            }
        }
        let ncx = spine.attributes["toc"].flatMap { items[$0] } ?? manifest.first { $0.attributes["media-type"] == "application/x-dtbncx+xml" }
        if navigation.isEmpty, let href = ncx?.attributes["href"], let path = relative(href, to: root), let doc = try xml(path, from: archive) {
            func entries(_ nodes: [XMLPart]) -> [Navigation] {
                nodes.filter { $0.name == "navPoint" }.map { node in
                    let href = node.children.first(where: { $0.name == "content" })?.attributes["src"]
                    let name = node.children.first { $0.name == "navLabel" }?.first("text")?.text.trimmed ?? "Ĉapitro"
                    return Navigation(title: name, target: href.flatMap { target($0, relativeTo: path) }, children: entries(node.children))
                }
            }
            navigation = entries(doc.first("navMap")?.children ?? [])
        }
        var labels = [String: String]()
        func gather(_ entries: [Navigation]) {
            for entry in entries {
                if let key = entry.target, labels[key] == nil { labels[key] = entry.title }
                gather(entry.children)
            }
        }
        gather(navigation)
        var anchors = [String: (Int, Int)]()
        for item in spine.children where item.name == "itemref" {
            try Task.checkCancellation()
            if item.attributes["linear"] == "no" { continue }
            guard let id = item.attributes["idref"], let href = items[id]?.attributes["href"],
                  let path = relative(href, to: root) else { throw ParoluError("La EPUB-legordo estas difektita.") }
            guard let data = try entry(path, from: archive) else { throw ParoluError("Mankas EPUB-ĉapitro.") }
            let start = book.chapters.count
            let pathPrefix = path + "#"
            let boundaries = Dictionary(uniqueKeysWithValues: labels.filter { $0.key.hasPrefix(pathPrefix) }
                .map { (String($0.key.dropFirst(pathPrefix.count)), $0.value) })
            let parsed = try html(decode(data), title: labels[path] ?? "Ĉapitro \(start + 1)", spine: true, boundaries: boundaries)
            guard parsed.book.chapters.contains(where: { !$0.text.trimmed.isEmpty }) else { continue }
            anchors[path] = (start, 0)
            for (key, value) in parsed.anchors { anchors[pathPrefix + key] = (start + value.0, value.1) }
            var chapters = parsed.book.chapters
            if let title = labels[path] { chapters[0].title = title }
            book.chapters += chapters
        }
        func resolve(_ entries: [Navigation]) -> [ContentsEntry] {
            entries.compactMap { entry in
                let children = resolve(entry.children)
                let position = entry.target.flatMap { anchors[$0] } ?? children.first.map { ($0.chapter, $0.offset) }
                guard let position else { return nil }
                return ContentsEntry(title: entry.title, chapter: position.0, offset: position.1, children: children)
            }
        }
        book.contents = resolve(navigation)
        return book
    }
}

final class XMLPart: NSObject, XMLParserDelegate {
    let name: String
    let attributes: [String: String]
    var children = [XMLPart]()
    private var fragments = [Any]()
    private var stack = [XMLPart]()
    private var invalid = false

    var text: String { text(replacing: { _ in nil }) }
    func text(replacing replacement: (XMLPart) -> String?) -> String {
        fragments.map { fragment in
            guard let element = fragment as? XMLPart else { return fragment as? String ?? "" }
            return replacement(element) ?? element.text(replacing: replacement)
        }.joined()
    }
    init(name: String, attributes: [String: String] = [:]) {
        self.name = name
        self.attributes = attributes
    }

    static func parse(_ data: Data) throws -> XMLPart {
        let document = XMLPart(name: "")
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = document
        guard parser.parse(), !document.invalid, let root = document.children.first else {
            throw ParoluError("La XML-enhavo de la dokumento ne validas.")
        }
        return root
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if stack.count >= 128 || Task.isCancelled { invalid = true; parser.abortParsing(); return }
        var fields = [String: String]()
        for (key, value) in attributes { fields[Self.local(key)] = value }
        let child = XMLPart(name: Self.local(name), attributes: fields)
        let parent = stack.last ?? self
        parent.children.append(child)
        parent.fragments.append(child)
        stack.append(child)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.fragments.append(string) }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { stack.last?.fragments.append(String(decoding: data, as: UTF8.self)) }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { invalid = true; parser.abortParsing() }
    func first(_ name: String) -> XMLPart? {
        if self.name == name { return self }
        for child in children { if let result = child.first(name) { return result } }
        return nil
    }
    func descendants(_ names: String..., stopAtMatch: Bool = false, excluding: [String] = [],
                     wordAlternates: Bool = false) -> [XMLPart] {
        let names = Set(names)
        var result = [XMLPart]()
        func collect(_ node: XMLPart) {
            guard !excluding.contains(node.name) else { return }
            if names.contains(node.name) {
                result.append(node)
                if stopAtMatch { return }
            }
            if wordAlternates, node.name == "AlternateContent" {
                let choice = node.children.first { branch in
                    branch.name == "Choice" && !branch.descendants("t", "tab", "br", excluding: ["pPr", "rPr"]).isEmpty
                }
                    ?? node.children.first { $0.name == "Fallback" }
                if let choice { collect(choice) }
            } else {
                node.children.forEach(collect)
            }
        }
        children.forEach(collect)
        return result
    }
    private static func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init) ?? name }
}

enum FileDigest {
    static func sha256(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
